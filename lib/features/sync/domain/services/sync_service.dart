import '../../../notes/domain/models/note.dart';
import '../../../notes/domain/repositories/note_repository.dart';
import '../../../tags/domain/models/tag.dart';
import '../../../tags/domain/repositories/tag_repository.dart';
import '../models/sync_payload.dart';
import '../models/sync_result.dart';
import '../models/sync_snapshot.dart';
import '../models/webdav_config.dart';
import '../repositories/sync_config_repository.dart';
import '../repositories/webdav_client.dart';
import 'sync_crypto_service.dart';
import 'sync_merge_engine.dart';

/// WebDAV 端到端加密同步与快照备份核心编排服务
///
/// 远端目录结构 (位于 `<serverUrl>/<remoteDir>/`)：
/// - `sync-v1.fnenc`：双向合并使用的最新加密状态文件
/// - `backups/feathernote-YYYYMMDD-HHMMSS.fnenc`：按时间归档的加密快照备份
class SyncService {
  static const syncFileName = 'sync-v1.fnenc';
  static const backupsDirName = 'backups';
  static const snapshotPrefix = 'feathernote-';
  static const snapshotExtension = '.fnenc';

  final NoteRepository _noteRepo;
  final TagRepository _tagRepo;
  final WebDavClient _webDav;
  final SyncConfigRepository _configRepo;
  final SyncCryptoService _crypto;
  final DateTime Function() _nowProvider;

  SyncService({
    required NoteRepository noteRepository,
    required TagRepository tagRepository,
    required WebDavClient webDavClient,
    required SyncConfigRepository configRepository,
    required SyncCryptoService cryptoService,
    DateTime Function()? nowProvider,
  })  : _noteRepo = noteRepository,
        _tagRepo = tagRepository,
        _webDav = webDavClient,
        _configRepo = configRepository,
        _crypto = cryptoService,
        _nowProvider = nowProvider ?? DateTime.now;

  /// 测试 WebDAV 连接并探测远端是否已有同步文件与历史快照
  Future<WebDavConnectionStatus> testConnection(WebDavConfig config) async {
    await _webDav.testConnection(config);

    WebDavResource? syncFile;
    try {
      syncFile = await _webDav.statFile(config, syncFileName);
    } on SyncServerException catch (e) {
      // 远端同步目录尚不存在时返回 404/409 属于正常首次使用场景
      if (e.statusCode != 404 && e.statusCode != 409) rethrow;
    }

    var snapshotCount = 0;
    try {
      final snapshots = await listSnapshots(config);
      snapshotCount = snapshots.length;
    } on SyncServerException catch (e) {
      if (e.statusCode != 404 && e.statusCode != 409) rethrow;
    }

    return WebDavConnectionStatus(
      hasRemoteSyncFile: syncFile != null && !syncFile.isDirectory,
      remoteSyncFileSize: syncFile?.sizeBytes,
      remoteSyncLastModified: syncFile?.lastModified,
      snapshotCount: snapshotCount,
    );
  }

  /// 执行智能双向加密同步 (支持 ETag 无变更快速跳过与三向合并)
  ///
  /// [overwriteRemote] 为 true 时跳过下载合并，直接用本机数据重新加密覆盖云端
  /// (适用于用户更换加密口令或以本机为准重建云端状态)。
  Future<SyncSummary> syncNow({
    required WebDavConfig config,
    String? passphraseOverride,
    bool overwriteRemote = false,
  }) async {
    final passphrase = _resolvePassphrase(config, passphraseOverride);
    final now = _nowProvider().toUtc();
    final deviceId = await _configRepo.getOrCreateDeviceId();

    final localNotes = await _noteRepo.getAllNotes();
    final localTags = await _tagRepo.getAllTags();
    final savedManifest = await _configRepo.loadManifest();
    final validBase =
        savedManifest != null && savedManifest.scopeKey == config.scopeKey
            ? savedManifest
            : null;

    await _webDav.ensureDirectory(config);

    // 1. 快速跳过路径：本地数据摘要和远端 ETag 均未变化时，仅需 1 次 PROPFIND
    if (!overwriteRemote &&
        validBase != null &&
        validBase.lastRemoteEtag != null) {
      final remoteStat = await _webDav.statFile(config, syncFileName);
      final currentLocalHash = SyncMergeEngine.computeLocalStateHash(
        localNotes,
        localTags,
      );
      if (remoteStat != null &&
          remoteStat.etag != null &&
          remoteStat.etag == validBase.lastRemoteEtag &&
          currentLocalHash == validBase.localStateHash) {
        final refreshedManifest = SyncMergeEngine.buildManifest(
          scopeKey: config.scopeKey,
          syncedAt: now,
          notes: localNotes,
          tags: localTags,
          remoteEtag: remoteStat.etag,
        );
        await _configRepo.saveManifest(refreshedManifest);
        return SyncSummary(
          syncedAt: now,
          totalNotes: localNotes.length,
          totalTags: localTags.length,
          alreadyUpToDate: true,
        );
      }
    }

    // 2. 拉取远端密文文件 (若强制覆盖云端则跳过下载)
    final remoteFile = overwriteRemote
        ? null
        : await _webDav.getFile(config, syncFileName);

    // 3. 云端尚无同步文件 (首次同步) 或强制用本机覆盖云端
    if (remoteFile == null) {
      final payload = SyncPayload(
        deviceId: deviceId,
        syncedAt: now,
        notes: localNotes,
        tags: localTags,
      );
      final encrypted = await _crypto.encryptPayload(
        payload,
        passphrase: passphrase,
      );
      final newEtag = await _webDav.putFile(config, syncFileName, encrypted);

      final manifest = SyncMergeEngine.buildManifest(
        scopeKey: config.scopeKey,
        syncedAt: now,
        notes: localNotes,
        tags: localTags,
        remoteEtag: newEtag,
      );
      await _configRepo.saveManifest(manifest);

      return SyncSummary(
        syncedAt: now,
        uploadedCount: localNotes.length,
        totalNotes: localNotes.length,
        totalTags: localTags.length,
        initializedRemote: !overwriteRemote,
      );
    }

    // 4. 解密远端载荷并执行三向合并
    final remotePayload = await _crypto.decryptPayload(
      remoteFile.bytes,
      passphrase: passphrase,
    );

    final mergeResult = SyncMergeEngine.merge(
      localNotes: localNotes,
      localTags: localTags,
      remotePayload: remotePayload,
      baseManifest: validBase,
      now: now,
    );

    // 5. 先落盘本地变更
    if (mergeResult.localNoteDeleteIds.isNotEmpty) {
      await _noteRepo.deleteNotesByIds(mergeResult.localNoteDeleteIds);
    }
    if (mergeResult.localNoteUpserts.isNotEmpty) {
      await _noteRepo.importNotes(mergeResult.localNoteUpserts);
    }
    if (mergeResult.localTagDeleteNames.isNotEmpty) {
      await _tagRepo.deleteTagsByNames(mergeResult.localTagDeleteNames);
    }
    if (mergeResult.localTagUpserts.isNotEmpty) {
      await _tagRepo.importTags(mergeResult.localTagUpserts);
    }

    // 6. 若合并后与远端存在差异则加密上传
    var finalEtag = remoteFile.etag;
    if (mergeResult.needsRemoteUpload) {
      final nextPayload = SyncPayload(
        deviceId: deviceId,
        syncedAt: now,
        notes: mergeResult.mergedNotes,
        tags: mergeResult.mergedTags,
        deletedNotes: mergeResult.mergedDeletedNotes,
        deletedTags: mergeResult.mergedDeletedTags,
      );
      final encrypted = await _crypto.encryptPayload(
        nextPayload,
        passphrase: passphrase,
      );
      finalEtag = await _webDav.putFile(config, syncFileName, encrypted);
    }

    // 7. 持久化最新同步基线
    final nextManifest = SyncMergeEngine.buildManifest(
      scopeKey: config.scopeKey,
      syncedAt: now,
      notes: mergeResult.mergedNotes,
      tags: mergeResult.mergedTags,
      remoteEtag: finalEtag,
    );
    await _configRepo.saveManifest(nextManifest);

    final noOp = !mergeResult.hasLocalChanges && !mergeResult.needsRemoteUpload;
    return SyncSummary(
      syncedAt: now,
      uploadedCount: mergeResult.uploadedCount,
      downloadedCount: mergeResult.downloadedCount,
      deletedLocallyCount: mergeResult.deletedLocallyCount,
      deletedRemotelyCount: mergeResult.deletedRemotelyCount,
      conflictCopiesCreated: mergeResult.conflictCopiesCreated,
      totalNotes: mergeResult.mergedNotes.length,
      totalTags: mergeResult.mergedTags.length,
      alreadyUpToDate: noOp,
    );
  }

  /// 创建一份独立的带时间戳加密备份快照并上传至 `backups/`，超出上限自动清理最早快照
  Future<SyncSnapshot> createBackupSnapshot({
    required WebDavConfig config,
    String? passphraseOverride,
  }) async {
    final passphrase = _resolvePassphrase(config, passphraseOverride);
    final nowLocal = _nowProvider();
    final nowUtc = nowLocal.toUtc();
    final deviceId = await _configRepo.getOrCreateDeviceId();

    final localNotes = await _noteRepo.getAllNotes();
    final localTags = await _tagRepo.getAllTags();

    final payload = SyncPayload(
      deviceId: deviceId,
      syncedAt: nowUtc,
      notes: localNotes,
      tags: localTags,
    );
    final encrypted = await _crypto.encryptPayload(
      payload,
      passphrase: passphrase,
    );

    await _webDav.ensureDirectory(config, subPath: backupsDirName);

    final fileName =
        '$snapshotPrefix${_formatSnapshotTimestamp(nowLocal)}$snapshotExtension';
    final remotePath = '$backupsDirName/$fileName';
    final etag = await _webDav.putFile(config, remotePath, encrypted);

    // 清理超额历史快照 (失败不影响本次备份结果)
    try {
      await _pruneOldSnapshots(config);
    } catch (_) {}

    return SyncSnapshot(
      fileName: fileName,
      remotePath: remotePath,
      sizeBytes: encrypted.length,
      lastModified: nowUtc,
      etag: etag,
    );
  }

  /// 列出云端 `backups/` 中的加密快照，按时间倒序排列
  Future<List<SyncSnapshot>> listSnapshots(WebDavConfig config) async {
    final entries = await _webDav.listDirectory(
      config,
      subPath: backupsDirName,
    );

    final snapshots = entries
        .where(
          (e) =>
              !e.isDirectory &&
              e.name.toLowerCase().endsWith(snapshotExtension),
        )
        .map(
          (e) => SyncSnapshot(
            fileName: e.name,
            remotePath: e.relativePath,
            sizeBytes: e.sizeBytes,
            lastModified: e.lastModified ?? _parseTimestampFromName(e.name),
            etag: e.etag,
          ),
        )
        .toList();

    snapshots.sort((a, b) {
      final timeA = a.lastModified;
      final timeB = b.lastModified;
      if (timeA != null && timeB != null) {
        final cmp = timeB.compareTo(timeA);
        if (cmp != 0) return cmp;
      }
      return b.fileName.compareTo(a.fileName);
    });

    return snapshots;
  }

  /// 删除指定云端快照
  Future<void> deleteSnapshot(WebDavConfig config, SyncSnapshot snapshot) {
    return _webDav.deleteFile(config, snapshot.remotePath);
  }

  /// 下载并解密云端主同步文件用于恢复前预览确认
  Future<RestorePreview> previewRestoreFromSyncFile({
    required WebDavConfig config,
    String? passphraseOverride,
  }) async {
    final passphrase = _resolvePassphrase(config, passphraseOverride);
    final file = await _webDav.getFile(config, syncFileName);
    if (file == null) {
      throw const SyncServerException('云端暂无同步数据文件', statusCode: 404);
    }
    final payload = await _crypto.decryptPayload(
      file.bytes,
      passphrase: passphrase,
    );
    return RestorePreview(
      payload: payload,
      remoteEtag: file.etag,
      sourceLabel: '云端最新同步数据',
    );
  }

  /// 下载并解密指定云端快照用于恢复前预览确认
  Future<RestorePreview> previewRestoreFromSnapshot({
    required WebDavConfig config,
    required SyncSnapshot snapshot,
    String? passphraseOverride,
  }) async {
    final passphrase = _resolvePassphrase(config, passphraseOverride);
    final file = await _webDav.getFile(config, snapshot.remotePath);
    if (file == null) {
      throw const SyncServerException('该云端快照已不存在', statusCode: 404);
    }
    final payload = await _crypto.decryptPayload(
      file.bytes,
      passphrase: passphrase,
    );
    return RestorePreview(
      payload: payload,
      remoteEtag: null, // 快照并非主同步文件，不复用 ETag
      sourceLabel: snapshot.fileName,
    );
  }

  /// 将已解密预览的云端数据应用到本地数据库
  Future<SyncSummary> applyRestore({
    required WebDavConfig config,
    required RestorePreview preview,
    required RestoreMode mode,
  }) async {
    final now = _nowProvider().toUtc();
    final payload = preview.payload;

    if (mode == RestoreMode.replaceLocal) {
      final fullTags = _ensureReferencedTags(payload.tags, payload.notes, now);
      await _noteRepo.replaceAllNotes(payload.notes);
      await _tagRepo.replaceAllTags(fullTags);

      final manifest = SyncMergeEngine.buildManifest(
        scopeKey: config.scopeKey,
        syncedAt: now,
        notes: payload.notes,
        tags: fullTags,
        remoteEtag: preview.remoteEtag,
      );
      await _configRepo.saveManifest(manifest);

      return SyncSummary(
        syncedAt: now,
        downloadedCount: payload.notes.length,
        totalNotes: payload.notes.length,
        totalTags: fullTags.length,
      );
    }

    // 合并恢复：忽略墓碑与旧基线，避免误删本机已有笔记
    final localNotes = await _noteRepo.getAllNotes();
    final localTags = await _tagRepo.getAllTags();
    final mergeSafePayload = SyncPayload(
      version: payload.version,
      deviceId: payload.deviceId,
      syncedAt: payload.syncedAt,
      notes: payload.notes,
      tags: payload.tags,
      deletedNotes: const {},
      deletedTags: const {},
    );

    final mergeResult = SyncMergeEngine.merge(
      localNotes: localNotes,
      localTags: localTags,
      remotePayload: mergeSafePayload,
      baseManifest: null,
      now: now,
    );

    if (mergeResult.localNoteUpserts.isNotEmpty) {
      await _noteRepo.importNotes(mergeResult.localNoteUpserts);
    }
    if (mergeResult.localTagUpserts.isNotEmpty) {
      await _tagRepo.importTags(mergeResult.localTagUpserts);
    }

    return SyncSummary(
      syncedAt: now,
      downloadedCount: mergeResult.downloadedCount,
      conflictCopiesCreated: mergeResult.conflictCopiesCreated,
      totalNotes: mergeResult.mergedNotes.length,
      totalTags: mergeResult.mergedTags.length,
    );
  }

  Future<void> _pruneOldSnapshots(WebDavConfig config) async {
    final maxKeep = config.maxBackupSnapshots.clamp(1, 50);
    final snapshots = await listSnapshots(config);
    if (snapshots.length <= maxKeep) return;
    final toDelete = snapshots.sublist(maxKeep);
    for (final old in toDelete) {
      await _webDav.deleteFile(config, old.remotePath);
    }
  }

  String _resolvePassphrase(WebDavConfig config, String? override) {
    final candidate = override ?? config.passphrase;
    if (candidate.isEmpty) {
      throw const SyncConfigException('请输入端到端加密口令');
    }
    return candidate;
  }

  List<Tag> _ensureReferencedTags(
    List<Tag> tags,
    List<Note> notes,
    DateTime now,
  ) {
    final map = <String, Tag>{
      for (final t in tags)
        if (t.name.trim().isNotEmpty) t.name.trim(): t,
    };
    for (final note in notes) {
      for (final rawTag in note.tags) {
        final name = rawTag.trim().replaceAll(',', '');
        if (name.isNotEmpty && !map.containsKey(name)) {
          map[name] = Tag(id: name, name: name, createdAt: now);
        }
      }
    }
    return map.values.toList();
  }

  static String _formatSnapshotTimestamp(DateTime time) {
    String two(int value) => value.toString().padLeft(2, '0');
    return '${time.year}${two(time.month)}${two(time.day)}-'
        '${two(time.hour)}${two(time.minute)}${two(time.second)}';
  }

  static DateTime? _parseTimestampFromName(String fileName) {
    final match = _snapshotNameRegex.firstMatch(fileName);
    if (match == null) return null;
    final y = int.parse(match.group(1)!);
    final m = int.parse(match.group(2)!);
    final d = int.parse(match.group(3)!);
    final hh = int.parse(match.group(4)!);
    final mm = int.parse(match.group(5)!);
    final ss = int.parse(match.group(6)!);
    return DateTime(y, m, d, hh, mm, ss);
  }

  static final _snapshotNameRegex = RegExp(
    r'feathernote-(\d{4})(\d{2})(\d{2})-(\d{2})(\d{2})(\d{2})\.fnenc$',
  );
}
