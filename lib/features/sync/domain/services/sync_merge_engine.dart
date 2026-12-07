import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:uuid/uuid.dart';

import '../../../notes/domain/models/note.dart';
import '../../../tags/domain/models/tag.dart';
import '../models/sync_manifest.dart';
import '../models/sync_payload.dart';

/// 三向合并输出结果
class SyncMergeResult {
  /// 合并后的全量笔记 (用于生成新的云端载荷与同步基线)
  final List<Note> mergedNotes;

  /// 合并后的全量标签
  final List<Tag> mergedTags;

  /// 合并后的笔记永久删除墓碑
  final Map<String, DateTime> mergedDeletedNotes;

  /// 合并后的标签永久删除墓碑
  final Map<String, DateTime> mergedDeletedTags;

  /// 需要写入本地 SQLite 的新增/更新笔记 (含冲突副本)
  final List<Note> localNoteUpserts;

  /// 需要从本地 SQLite 永久删除的笔记 ID
  final List<String> localNoteDeleteIds;

  /// 需要写入/更新本地的标签
  final List<Tag> localTagUpserts;

  /// 需要从本地删除的标签名称
  final List<String> localTagDeleteNames;

  /// 合并后的结果与远端是否不同，决定是否需要回传 PUT
  final bool needsRemoteUpload;

  final int uploadedCount;
  final int downloadedCount;
  final int deletedLocallyCount;
  final int deletedRemotelyCount;
  final int conflictCopiesCreated;

  const SyncMergeResult({
    required this.mergedNotes,
    required this.mergedTags,
    required this.mergedDeletedNotes,
    required this.mergedDeletedTags,
    required this.localNoteUpserts,
    required this.localNoteDeleteIds,
    required this.localTagUpserts,
    required this.localTagDeleteNames,
    required this.needsRemoteUpload,
    required this.uploadedCount,
    required this.downloadedCount,
    required this.deletedLocallyCount,
    required this.deletedRemotelyCount,
    required this.conflictCopiesCreated,
  });

  bool get hasLocalChanges =>
      localNoteUpserts.isNotEmpty ||
      localNoteDeleteIds.isNotEmpty ||
      localTagUpserts.isNotEmpty ||
      localTagDeleteNames.isNotEmpty;
}

/// 纯函数三向合并引擎 (无副作用、确定性可测)
///
/// 合并原则：
/// 1. 仅单边修改：修改方自动胜出，静默同步。
/// 2. 双边并发修改：较新的 `updatedAt` 保留原 ID；若标题或正文内容不同，
///    将另一版本保存为带「（同步冲突副本）」后缀的新笔记，确保绝不静默丢字。
/// 3. 永久删除传播：借助上次同步基线 + 云端墓碑双向传播永久删除；
///    若另一端在删除后又有新编辑，编辑优先于删除，防止误丢新内容。
/// 4. Drift SQLite 时间戳精度为秒级，语义哈希不包含毫秒级时间戳，
///    彻底避免往返序列化引起的伪冲突或重复上传。
class SyncMergeEngine {
  static const conflictTitleSuffix = '（同步冲突副本）';

  /// 墓碑保留时长，超期后自动清理避免云端载荷无限增长
  static const tombstoneRetention = Duration(days: 90);

  static const _uuid = Uuid();

  /// 计算单条笔记的语义内容摘要 (忽略毫秒时间戳，仅覆盖业务内容与状态)
  static String computeNoteHash(Note note) {
    final canonical = jsonEncode({
      'title': note.title,
      'content': note.content,
      'colorId': note.colorId,
      'isPinned': note.isPinned,
      'isArchived': note.isArchived,
      'isDeleted': note.isDeleted,
      'tags': note.tags,
    });
    return sha256.convert(utf8.encode(canonical)).toString();
  }

  /// 计算单个标签的语义摘要
  static String computeTagHash(Tag tag) {
    final canonical = jsonEncode({
      'name': tag.name.trim(),
      'color': tag.color,
    });
    return sha256.convert(utf8.encode(canonical)).toString();
  }

  /// 计算本地全量数据摘要，用于结合 ETag 快速判断是否完全无变化
  static String computeLocalStateHash(List<Note> notes, List<Tag> tags) {
    final noteHashes = notes
        .map((n) => '${n.id}:${computeNoteHash(n)}')
        .toList()
      ..sort();
    final tagHashes = tags
        .map((t) => '${t.name.trim()}:${computeTagHash(t)}')
        .toList()
      ..sort();
    return sha256
        .convert(utf8.encode(jsonEncode({'n': noteHashes, 't': tagHashes})))
        .toString();
  }

  /// 根据当前全量数据构造新的本地同步基线
  static SyncManifest buildManifest({
    required String scopeKey,
    required DateTime syncedAt,
    required List<Note> notes,
    required List<Tag> tags,
    String? remoteEtag,
  }) {
    return SyncManifest(
      scopeKey: scopeKey,
      lastSyncedAt: syncedAt.toUtc(),
      lastRemoteEtag: remoteEtag,
      localStateHash: computeLocalStateHash(notes, tags),
      notes: {
        for (final note in notes)
          note.id: SyncNoteBaseline(
            hash: computeNoteHash(note),
            updatedAtSeconds: _epochSec(note.updatedAt),
          ),
      },
      tags: {
        for (final tag in tags)
          if (tag.name.trim().isNotEmpty)
            tag.name.trim(): SyncTagBaseline(
              color: tag.color,
              hash: computeTagHash(tag),
            ),
      },
    );
  }

  /// 执行本地与远端的三向合并
  static SyncMergeResult merge({
    required List<Note> localNotes,
    required List<Tag> localTags,
    required SyncPayload remotePayload,
    SyncManifest? baseManifest,
    DateTime? now,
    String Function()? idGenerator,
  }) {
    final currentTime = (now ?? DateTime.now()).toUtc();
    final nextId = idGenerator ?? _uuid.v4;

    final localNoteMap = <String, Note>{
      for (final n in localNotes) n.id: n,
    };
    final remoteNoteMap = <String, Note>{
      for (final n in remotePayload.notes) n.id: n,
    };
    final baseNotes = baseManifest?.notes ?? const <String, SyncNoteBaseline>{};

    final mergedNotes = <Note>[];
    final localNoteUpserts = <Note>[];
    final localNoteDeleteIds = <String>[];
    final mergedDeletedNotes = Map<String, DateTime>.from(
      remotePayload.deletedNotes,
    );

    var uploadedCount = 0;
    var downloadedCount = 0;
    var deletedLocallyCount = 0;
    var deletedRemotelyCount = 0;
    var conflictCopiesCreated = 0;

    final allNoteIds = <String>{...localNoteMap.keys, ...remoteNoteMap.keys}
        .toList()
      ..sort();

    for (final id in allNoteIds) {
      final local = localNoteMap[id];
      final remote = remoteNoteMap[id];
      final base = baseNotes[id];

      if (local != null && remote == null) {
        // 仅本地存在
        final remoteDeletedAt = remotePayload.deletedNotes[id];
        if (remoteDeletedAt != null) {
          final localSec = _epochSec(local.updatedAt);
          final deletedSec = _epochSec(remoteDeletedAt);
          if (deletedSec >= localSec) {
            // 远端在本地最后编辑之后永久删除 -> 传播到本地删除
            localNoteDeleteIds.add(id);
            deletedLocallyCount++;
          } else {
            // 本地有更新的编辑 -> 编辑优先于过时删除
            mergedNotes.add(local);
            mergedDeletedNotes.remove(id);
            uploadedCount++;
          }
        } else {
          // 本地新建笔记 (或远端尚未同步) -> 保留并上传
          mergedNotes.add(local);
          uploadedCount++;
        }
      } else if (local == null && remote != null) {
        // 仅远端存在
        if (base != null) {
          final remoteHash = computeNoteHash(remote);
          if (remoteHash == base.hash) {
            // 远端未修改，本地自上次同步后已永久删除 -> 传播删除至远端
            mergedDeletedNotes[id] = currentTime;
            deletedRemotelyCount++;
          } else {
            // 远端在另一设备上有新改动 -> 保留远端编辑，避免丢失内容
            mergedNotes.add(remote);
            localNoteUpserts.add(remote);
            mergedDeletedNotes.remove(id);
            downloadedCount++;
          }
        } else {
          // 另一设备新建笔记 -> 拉取到本地
          mergedNotes.add(remote);
          localNoteUpserts.add(remote);
          mergedDeletedNotes.remove(id);
          downloadedCount++;
        }
      } else if (local != null && remote != null) {
        // 两边都存在
        mergedDeletedNotes.remove(id);
        final localHash = computeNoteHash(local);
        final remoteHash = computeNoteHash(remote);

        if (localHash == remoteHash) {
          // 语义内容完全一致，保留较新时间戳版本即可
          mergedNotes.add(
            _epochSec(local.updatedAt) >= _epochSec(remote.updatedAt)
                ? local
                : remote,
          );
          continue;
        }

        if (base != null && remoteHash == base.hash) {
          // 仅本地变更
          mergedNotes.add(local);
          uploadedCount++;
          continue;
        }

        if (base != null && localHash == base.hash) {
          // 仅远端变更
          mergedNotes.add(remote);
          localNoteUpserts.add(remote);
          downloadedCount++;
          continue;
        }

        // 双边均已变更 (或首次合并同 ID 但内容不同)：按最后修改时间决策 + 冲突文本副本保护
        final localSec = _epochSec(local.updatedAt);
        final remoteSec = _epochSec(remote.updatedAt);
        final bool localWins;
        if (localSec != remoteSec) {
          localWins = localSec > remoteSec;
        } else {
          // 同秒修改使用确定性哈希比较，确保多设备独立收敛到相同胜出者
          localWins = localHash.compareTo(remoteHash) >= 0;
        }

        final winner = localWins ? local : remote;
        final loser = localWins ? remote : local;

        mergedNotes.add(winner);
        if (localWins) {
          uploadedCount++;
        } else {
          localNoteUpserts.add(remote);
          downloadedCount++;
        }

        if (winner.title != loser.title || winner.content != loser.content) {
          final conflictCopy = _buildConflictCopy(
            loser: loser,
            newId: nextId(),
            now: currentTime,
          );
          mergedNotes.add(conflictCopy);
          localNoteUpserts.add(conflictCopy);
          conflictCopiesCreated++;
          uploadedCount++;
        }
      }
    }

    // ---- 合并标签 (以规范化名称作为跨设备唯一标识) ----
    final referencedTagNames = <String>{};
    for (final note in mergedNotes) {
      for (final rawTag in note.tags) {
        final clean = rawTag.trim().replaceAll(',', '');
        if (clean.isNotEmpty) referencedTagNames.add(clean);
      }
    }

    final localTagMap = <String, Tag>{
      for (final t in localTags)
        if (t.name.trim().isNotEmpty) t.name.trim(): t,
    };
    final remoteTagMap = <String, Tag>{
      for (final t in remotePayload.tags)
        if (t.name.trim().isNotEmpty) t.name.trim(): t,
    };
    final baseTags = baseManifest?.tags ?? const <String, SyncTagBaseline>{};

    final mergedTagMap = <String, Tag>{};
    final localTagUpserts = <Tag>[];
    final localTagDeleteNames = <String>[];
    final mergedDeletedTags = Map<String, DateTime>.from(
      remotePayload.deletedTags,
    );

    final allTagNames = <String>{...localTagMap.keys, ...remoteTagMap.keys}
        .toList()
      ..sort();

    for (final name in allTagNames) {
      final localTag = localTagMap[name];
      final remoteTag = remoteTagMap[name];
      final baseTag = baseTags[name];
      final isReferenced = referencedTagNames.contains(name);

      if (localTag != null && remoteTag == null) {
        if (remotePayload.deletedTags.containsKey(name) && !isReferenced) {
          localTagDeleteNames.add(name);
        } else {
          mergedTagMap[name] = localTag;
          mergedDeletedTags.remove(name);
        }
      } else if (localTag == null && remoteTag != null) {
        if (baseTag != null && !isReferenced) {
          mergedDeletedTags[name] = currentTime;
        } else {
          mergedTagMap[name] = remoteTag;
          localTagUpserts.add(remoteTag);
          mergedDeletedTags.remove(name);
        }
      } else if (localTag != null && remoteTag != null) {
        mergedDeletedTags.remove(name);
        if (localTag.color == remoteTag.color) {
          mergedTagMap[name] = localTag;
        } else if (baseTag != null && remoteTag.color == baseTag.color) {
          mergedTagMap[name] = localTag;
        } else if (baseTag != null && localTag.color == baseTag.color) {
          mergedTagMap[name] = remoteTag;
          localTagUpserts.add(remoteTag);
        } else if (localTag.color != null && remoteTag.color == null) {
          mergedTagMap[name] = localTag;
        } else {
          mergedTagMap[name] = remoteTag;
          localTagUpserts.add(remoteTag);
        }
      }
    }

    // 兜底：确保所有被存活笔记引用的标签都存在于标签列表中
    for (final name in referencedTagNames) {
      mergedDeletedTags.remove(name);
      if (!mergedTagMap.containsKey(name)) {
        final created = Tag(id: name, name: name, createdAt: currentTime);
        mergedTagMap[name] = created;
        localTagUpserts.add(created);
      }
    }

    // 清理过期墓碑
    final cutoff = currentTime.subtract(tombstoneRetention);
    mergedDeletedNotes.removeWhere((_, deletedAt) => deletedAt.isBefore(cutoff));
    mergedDeletedTags.removeWhere((_, deletedAt) => deletedAt.isBefore(cutoff));

    final mergedTags = mergedTagMap.values.toList()
      ..sort((a, b) => a.name.compareTo(b.name));

    // 判定远端是否需要回传 PUT：对比合并结果与远端原载荷的语义指纹
    final remoteStateHash = _computePayloadDigest(
      notes: remotePayload.notes,
      tags: remotePayload.tags,
      deletedNotes: remotePayload.deletedNotes,
      deletedTags: remotePayload.deletedTags,
    );
    final mergedStateHash = _computePayloadDigest(
      notes: mergedNotes,
      tags: mergedTags,
      deletedNotes: mergedDeletedNotes,
      deletedTags: mergedDeletedTags,
    );

    return SyncMergeResult(
      mergedNotes: mergedNotes,
      mergedTags: mergedTags,
      mergedDeletedNotes: mergedDeletedNotes,
      mergedDeletedTags: mergedDeletedTags,
      localNoteUpserts: localNoteUpserts,
      localNoteDeleteIds: localNoteDeleteIds,
      localTagUpserts: localTagUpserts,
      localTagDeleteNames: localTagDeleteNames,
      needsRemoteUpload: remoteStateHash != mergedStateHash,
      uploadedCount: uploadedCount,
      downloadedCount: downloadedCount,
      deletedLocallyCount: deletedLocallyCount,
      deletedRemotelyCount: deletedRemotelyCount,
      conflictCopiesCreated: conflictCopiesCreated,
    );
  }

  static Note _buildConflictCopy({
    required Note loser,
    required String newId,
    required DateTime now,
  }) {
    final baseTitle = loser.title.trim().isNotEmpty
        ? loser.title.trim()
        : loser.displayTitle;
    final conflictTitle = baseTitle.endsWith(conflictTitleSuffix)
        ? baseTitle
        : '$baseTitle$conflictTitleSuffix';
    return Note(
      id: newId,
      title: conflictTitle,
      content: loser.content,
      colorId: loser.colorId,
      isPinned: false,
      isArchived: loser.isArchived,
      isDeleted: false,
      tags: List<String>.from(loser.tags),
      createdAt: loser.createdAt,
      updatedAt: now,
      deletedAt: null,
    );
  }

  static String _computePayloadDigest({
    required List<Note> notes,
    required List<Tag> tags,
    required Map<String, DateTime> deletedNotes,
    required Map<String, DateTime> deletedTags,
  }) {
    final noteDigests = notes
        .map((n) => '${n.id}:${computeNoteHash(n)}')
        .toList()
      ..sort();
    final tagDigests = tags
        .map((t) => '${t.name.trim()}:${computeTagHash(t)}')
        .toList()
      ..sort();
    final delNotes = deletedNotes.entries
        .map((e) => '${e.key}:${_epochSec(e.value)}')
        .toList()
      ..sort();
    final delTags = deletedTags.entries
        .map((e) => '${e.key}:${_epochSec(e.value)}')
        .toList()
      ..sort();

    return sha256
        .convert(
          utf8.encode(
            jsonEncode({
              'n': noteDigests,
              't': tagDigests,
              'dn': delNotes,
              'dt': delTags,
            }),
          ),
        )
        .toString();
  }

  static int _epochSec(DateTime time) =>
      time.toUtc().millisecondsSinceEpoch ~/ 1000;
}
