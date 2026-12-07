import 'package:flutter_test/flutter_test.dart';
import 'package:feathernote/features/notes/domain/models/note.dart';
import 'package:feathernote/features/sync/domain/models/sync_payload.dart';
import 'package:feathernote/features/sync/domain/services/sync_merge_engine.dart';
import 'package:feathernote/features/tags/domain/models/tag.dart';

void main() {
  final baseTime = DateTime.utc(2026, 12, 1, 10, 0, 0);

  Note makeNote({
    required String id,
    String title = '标题',
    String content = '正文',
    String colorId = 'default',
    bool isPinned = false,
    bool isArchived = false,
    bool isDeleted = false,
    List<String> tags = const [],
    DateTime? updatedAt,
  }) {
    final t = updatedAt ?? baseTime;
    return Note(
      id: id,
      title: title,
      content: content,
      colorId: colorId,
      isPinned: isPinned,
      isArchived: isArchived,
      isDeleted: isDeleted,
      tags: tags,
      createdAt: baseTime,
      updatedAt: t,
      deletedAt: isDeleted ? t : null,
    );
  }

  group('SyncMergeEngine 三向合并', () {
    test('首次无基线合并：两端独有笔记与标签取并集', () {
      final localNote = makeNote(id: 'n-local', title: '本机笔记', tags: ['本机']);
      final remoteNote = makeNote(id: 'n-remote', title: '云端笔记', tags: ['云端']);

      final result = SyncMergeEngine.merge(
        localNotes: [localNote],
        localTags: [Tag(id: '本机', name: '本机', color: 'sakura', createdAt: baseTime)],
        remotePayload: SyncPayload(
          deviceId: 'remote',
          syncedAt: baseTime,
          notes: [remoteNote],
          tags: [Tag(id: '云端', name: '云端', color: 'sky', createdAt: baseTime)],
        ),
        baseManifest: null,
        now: baseTime.add(const Duration(minutes: 5)),
      );

      expect(result.mergedNotes.map((n) => n.id), containsAll(['n-local', 'n-remote']));
      expect(result.localNoteUpserts.map((n) => n.id), ['n-remote']);
      expect(result.mergedTags.map((t) => t.name), containsAll(['本机', '云端']));
      expect(result.needsRemoteUpload, isTrue);
      expect(result.uploadedCount, 1);
      expect(result.downloadedCount, 1);
      expect(result.conflictCopiesCreated, 0);
    });

    test('仅单边修改时由修改方胜出且不产生冲突副本', () {
      final original = makeNote(id: 'n1', content: 'v1');
      final manifest = SyncMergeEngine.buildManifest(
        scopeKey: 'scope',
        syncedAt: baseTime,
        notes: [original],
        tags: const [],
      );

      // 场景 A: 仅本地修改
      final localEdited = original.copyWith(
        content: 'v2-local',
        updatedAt: baseTime.add(const Duration(minutes: 1)),
      );
      final resLocal = SyncMergeEngine.merge(
        localNotes: [localEdited],
        localTags: const [],
        remotePayload: SyncPayload(
          deviceId: 'remote',
          syncedAt: baseTime,
          notes: [original],
          tags: const [],
        ),
        baseManifest: manifest,
        now: baseTime.add(const Duration(minutes: 2)),
      );
      expect(resLocal.mergedNotes.single.content, 'v2-local');
      expect(resLocal.localNoteUpserts, isEmpty);
      expect(resLocal.needsRemoteUpload, isTrue);
      expect(resLocal.conflictCopiesCreated, 0);

      // 场景 B: 仅远端修改
      final remoteEdited = original.copyWith(
        content: 'v2-remote',
        updatedAt: baseTime.add(const Duration(minutes: 1)),
      );
      final resRemote = SyncMergeEngine.merge(
        localNotes: [original],
        localTags: const [],
        remotePayload: SyncPayload(
          deviceId: 'remote',
          syncedAt: baseTime.add(const Duration(minutes: 1)),
          notes: [remoteEdited],
          tags: const [],
        ),
        baseManifest: manifest,
        now: baseTime.add(const Duration(minutes: 2)),
      );
      expect(resRemote.mergedNotes.single.content, 'v2-remote');
      expect(resRemote.localNoteUpserts.single.content, 'v2-remote');
      expect(resRemote.needsRemoteUpload, isFalse);
      expect(resRemote.conflictCopiesCreated, 0);
    });

    test('双边并发修改正文：较新版本保留原 ID，较旧版本生成冲突副本绝不丢字', () {
      final original = makeNote(id: 'n1', title: '会议纪要', content: '初稿');
      final manifest = SyncMergeEngine.buildManifest(
        scopeKey: 'scope',
        syncedAt: baseTime,
        notes: [original],
        tags: const [],
      );

      final localEdited = original.copyWith(
        content: '本机修改的段落',
        updatedAt: baseTime.add(const Duration(minutes: 5)),
      );
      final remoteEdited = original.copyWith(
        content: '另一台设备修改的段落',
        updatedAt: baseTime.add(const Duration(minutes: 10)),
      );

      final result = SyncMergeEngine.merge(
        localNotes: [localEdited],
        localTags: const [],
        remotePayload: SyncPayload(
          deviceId: 'remote',
          syncedAt: baseTime.add(const Duration(minutes: 10)),
          notes: [remoteEdited],
          tags: const [],
        ),
        baseManifest: manifest,
        now: baseTime.add(const Duration(minutes: 12)),
        idGenerator: () => 'conflict-copy-id',
      );

      expect(result.mergedNotes.length, 2);
      expect(result.conflictCopiesCreated, 1);

      final winner = result.mergedNotes.firstWhere((n) => n.id == 'n1');
      final copy = result.mergedNotes.firstWhere((n) => n.id == 'conflict-copy-id');

      expect(winner.content, '另一台设备修改的段落');
      expect(copy.title, '会议纪要（同步冲突副本）');
      expect(copy.content, '本机修改的段落');
      expect(copy.isDeleted, isFalse);
      expect(copy.deletedAt, isNull);
      expect(result.needsRemoteUpload, isTrue);
    });

    test('双边仅修改元数据 (如置顶/配色) 且标题正文相同，不创建冗余冲突副本', () {
      final original = makeNote(id: 'n1', title: '同标题', content: '同正文');
      final manifest = SyncMergeEngine.buildManifest(
        scopeKey: 'scope',
        syncedAt: baseTime,
        notes: [original],
        tags: const [],
      );

      final localMeta = original.copyWith(
        colorId: 'sakura',
        updatedAt: baseTime.add(const Duration(minutes: 2)),
      );
      final remoteMeta = original.copyWith(
        isPinned: true,
        updatedAt: baseTime.add(const Duration(minutes: 4)),
      );

      final result = SyncMergeEngine.merge(
        localNotes: [localMeta],
        localTags: const [],
        remotePayload: SyncPayload(
          deviceId: 'remote',
          syncedAt: baseTime.add(const Duration(minutes: 4)),
          notes: [remoteMeta],
          tags: const [],
        ),
        baseManifest: manifest,
        now: baseTime.add(const Duration(minutes: 5)),
      );

      expect(result.mergedNotes.length, 1);
      expect(result.mergedNotes.single.isPinned, isTrue);
      expect(result.conflictCopiesCreated, 0);
    });

    test('永久删除传播：本地删掉未变更笔记会写入云端墓碑；若远端有新编辑则编辑优先', () {
      final nUnchanged = makeNote(id: 'n-del', content: '旧内容');
      final nEditedRemote = makeNote(id: 'n-keep', content: '旧内容');
      final manifest = SyncMergeEngine.buildManifest(
        scopeKey: 'scope',
        syncedAt: baseTime,
        notes: [nUnchanged, nEditedRemote],
        tags: const [],
      );

      final remoteUpdated = nEditedRemote.copyWith(
        content: '远端刚补充的新内容',
        updatedAt: baseTime.add(const Duration(minutes: 3)),
      );

      final now = baseTime.add(const Duration(minutes: 5));
      final result = SyncMergeEngine.merge(
        localNotes: const [], // 本地两条都已永久删除
        localTags: const [],
        remotePayload: SyncPayload(
          deviceId: 'remote',
          syncedAt: baseTime.add(const Duration(minutes: 3)),
          notes: [nUnchanged, remoteUpdated],
          tags: const [],
        ),
        baseManifest: manifest,
        now: now,
      );

      expect(result.mergedNotes.map((n) => n.id), ['n-keep']);
      expect(result.mergedDeletedNotes.containsKey('n-del'), isTrue);
      expect(result.deletedRemotelyCount, 1);
      expect(result.downloadedCount, 1);
    });

    test('远端墓碑传播到本地：删除晚于本地修改则删除本地，本地修改晚于墓碑则复活', () {
      final nStaleLocal = makeNote(
        id: 'n-stale',
        updatedAt: baseTime,
      );
      final nNewerLocal = makeNote(
        id: 'n-resurrect',
        content: '删除后本地重新编辑过',
        updatedAt: baseTime.add(const Duration(minutes: 10)),
      );

      final result = SyncMergeEngine.merge(
        localNotes: [nStaleLocal, nNewerLocal],
        localTags: const [],
        remotePayload: SyncPayload(
          deviceId: 'remote',
          syncedAt: baseTime.add(const Duration(minutes: 5)),
          notes: const [],
          tags: const [],
          deletedNotes: {
            'n-stale': baseTime.add(const Duration(minutes: 5)),
            'n-resurrect': baseTime.add(const Duration(minutes: 5)),
          },
        ),
        baseManifest: null,
        now: baseTime.add(const Duration(minutes: 12)),
      );

      expect(result.localNoteDeleteIds, ['n-stale']);
      expect(result.deletedLocallyCount, 1);
      expect(result.mergedNotes.map((n) => n.id), ['n-resurrect']);
      expect(result.mergedDeletedNotes.containsKey('n-resurrect'), isFalse);
      expect(result.mergedDeletedNotes.containsKey('n-stale'), isTrue);
    });

    test('毫秒级时间戳差异不触发伪变更，过期墓碑自动清理', () {
      final nLocal = makeNote(
        id: 'n1',
        updatedAt: DateTime.utc(2026, 12, 1, 10, 0, 0, 0),
      );
      final nRemote = makeNote(
        id: 'n1',
        updatedAt: DateTime.utc(2026, 12, 1, 10, 0, 0, 789),
      );

      expect(
        SyncMergeEngine.computeNoteHash(nLocal),
        SyncMergeEngine.computeNoteHash(nRemote),
      );

      final now = DateTime.utc(2026, 12, 1, 12, 0, 0);
      final result = SyncMergeEngine.merge(
        localNotes: [nLocal],
        localTags: const [],
        remotePayload: SyncPayload(
          deviceId: 'remote',
          syncedAt: baseTime,
          notes: [nRemote],
          tags: const [],
          deletedNotes: {
            'ancient': now.subtract(const Duration(days: 100)),
          },
        ),
        baseManifest: null,
        now: now,
      );

      expect(result.localNoteUpserts, isEmpty);
      expect(result.mergedDeletedNotes, isEmpty);
    });
  });
}
