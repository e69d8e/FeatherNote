import 'dart:typed_data';

import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:feathernote/core/database/app_database.dart';
import 'package:feathernote/core/providers/database_provider.dart';
import 'package:feathernote/core/providers/shared_preferences_provider.dart';
import 'package:feathernote/features/notes/data/repositories/drift_note_repository.dart';
import 'package:feathernote/features/notes/domain/models/note.dart';
import 'package:feathernote/features/notes/presentation/controllers/note_list_controller.dart';
import 'package:feathernote/features/sync/data/shared_prefs_sync_config_repository.dart';
import 'package:feathernote/features/sync/domain/models/sync_result.dart';
import 'package:feathernote/features/sync/domain/models/webdav_config.dart';
import 'package:feathernote/features/sync/domain/repositories/webdav_client.dart';
import 'package:feathernote/features/sync/domain/services/sync_crypto_service.dart';
import 'package:feathernote/features/sync/domain/services/sync_service.dart';
import 'package:feathernote/features/sync/presentation/controllers/sync_controller.dart';
import 'package:feathernote/features/tags/data/repositories/drift_tag_repository.dart';
import 'package:feathernote/features/todos/presentation/controllers/todo_controller.dart';

/// 内存态伪 WebDAV 服务器，支持多设备共享与请求次数统计
class InMemoryWebDavServer implements WebDavClient {
  final Map<String, _StoredObject> _files = {};
  int getCount = 0;
  int putCount = 0;
  int statCount = 0;
  int _etagSeq = 0;
  Object? nextError;

  String _fullKey(WebDavConfig config, String relativePath) {
    final dir = config.normalizedRemoteDir;
    final cleanRel = WebDavConfig.normalizeRemoteDir(relativePath);
    return dir.isEmpty ? cleanRel : '$dir/$cleanRel';
  }

  void _checkError() {
    final err = nextError;
    if (err != null) throw err;
  }

  @override
  Future<void> testConnection(WebDavConfig config) async {
    _checkError();
  }

  @override
  Future<void> ensureDirectory(WebDavConfig config, {String? subPath}) async {
    _checkError();
  }

  @override
  Future<WebDavResource?> statFile(
    WebDavConfig config,
    String relativePath,
  ) async {
    _checkError();
    statCount++;
    final stored = _files[_fullKey(config, relativePath)];
    if (stored == null) return null;
    return WebDavResource(
      name: relativePath.split('/').last,
      relativePath: relativePath,
      isDirectory: false,
      sizeBytes: stored.bytes.length,
      lastModified: stored.lastModified,
      etag: stored.etag,
    );
  }

  @override
  Future<WebDavFileData?> getFile(
    WebDavConfig config,
    String relativePath,
  ) async {
    _checkError();
    getCount++;
    final stored = _files[_fullKey(config, relativePath)];
    if (stored == null) return null;
    return WebDavFileData(
      bytes: stored.bytes,
      etag: stored.etag,
      lastModified: stored.lastModified,
    );
  }

  @override
  Future<String?> putFile(
    WebDavConfig config,
    String relativePath,
    Uint8List bytes,
  ) async {
    _checkError();
    putCount++;
    final etag = '"etag-${++_etagSeq}"';
    _files[_fullKey(config, relativePath)] = _StoredObject(
      bytes: Uint8List.fromList(bytes),
      etag: etag,
      lastModified: DateTime.now().toUtc(),
    );
    return etag;
  }

  @override
  Future<List<WebDavResource>> listDirectory(
    WebDavConfig config, {
    String? subPath,
  }) async {
    _checkError();
    final prefix = _fullKey(config, subPath ?? '');
    final matchPrefix = prefix.isEmpty ? '' : '$prefix/';
    final result = <WebDavResource>[];
    for (final entry in _files.entries) {
      if (!entry.key.startsWith(matchPrefix)) continue;
      final rest = entry.key.substring(matchPrefix.length);
      if (rest.contains('/')) continue;
      final relPath =
          (subPath == null || subPath.isEmpty) ? rest : '$subPath/$rest';
      result.add(
        WebDavResource(
          name: rest,
          relativePath: relPath,
          isDirectory: false,
          sizeBytes: entry.value.bytes.length,
          lastModified: entry.value.lastModified,
          etag: entry.value.etag,
        ),
      );
    }
    return result;
  }

  @override
  Future<void> deleteFile(WebDavConfig config, String relativePath) async {
    _checkError();
    _files.remove(_fullKey(config, relativePath));
  }
}

class _StoredObject {
  final Uint8List bytes;
  final String etag;
  final DateTime lastModified;

  _StoredObject({
    required this.bytes,
    required this.etag,
    required this.lastModified,
  });
}

/// 独立的内存设备环境 (模拟旧手机与新手机)
class _FakeDevice {
  final AppDatabase db;
  final DriftNoteRepository noteRepo;
  final DriftTagRepository tagRepo;
  final SharedPrefsSyncConfigRepository configRepo;
  final SyncService syncService;

  _FakeDevice._({
    required this.db,
    required this.noteRepo,
    required this.tagRepo,
    required this.configRepo,
    required this.syncService,
  });

  static Future<_FakeDevice> create(
    InMemoryWebDavServer server, {
    required DateTime Function() clock,
  }) async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    final noteRepo = DriftNoteRepository(db);
    final tagRepo = DriftTagRepository(db);
    final configRepo = SharedPrefsSyncConfigRepository(prefs);
    const crypto = SyncCryptoService(pbkdf2Iterations: 1000, useIsolate: false);
    final service = SyncService(
      noteRepository: noteRepo,
      tagRepository: tagRepo,
      webDavClient: server,
      configRepository: configRepo,
      cryptoService: crypto,
      nowProvider: clock,
    );
    return _FakeDevice._(
      db: db,
      noteRepo: noteRepo,
      tagRepo: tagRepo,
      configRepo: configRepo,
      syncService: service,
    );
  }

  Future<void> dispose() => db.close();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  const sharedConfig = WebDavConfig(
    serverUrl: 'https://dav.jianguoyun.com/dav/',
    username: 'alice@example.com',
    password: 'app-password',
    remoteDir: 'FeatherNote',
    passphrase: 'e2ee-master-password',
    maxBackupSnapshots: 2,
  );

  group('多设备 WebDAV 加密同步与换机恢复端到端测试', () {
    late InMemoryWebDavServer server;
    late DateTime fakeNow;
    late _FakeDevice deviceA;
    late _FakeDevice deviceB;

    setUp(() async {
      server = InMemoryWebDavServer();
      fakeNow = DateTime.utc(2026, 12, 7, 10, 0, 0);
      deviceA = await _FakeDevice.create(server, clock: () => fakeNow);
      deviceB = await _FakeDevice.create(server, clock: () => fakeNow);
    });

    tearDown(() async {
      await deviceA.dispose();
      await deviceB.dispose();
    });

    test('完整换机与双端持续同步生命周期 (上传 -> 换机覆盖 -> 双向合并 -> 冲突副本 -> 永久删除 -> ETag 快跳)',
        () async {
      // 1. 旧设备 A 创建两条笔记与自定义颜色标签，并首次同步上传
      await deviceA.tagRepo.addTag('重要', color: 'sakura');
      await deviceA.noteRepo.saveNote(
        Note(
          id: 'n1',
          title: '密码备忘',
          content: '- [ ] 换机前备份',
          colorId: 'sakura',
          isPinned: true,
          tags: ['重要'],
          createdAt: fakeNow,
          updatedAt: fakeNow,
        ),
      );
      await deviceA.noteRepo.saveNote(
        Note(
          id: 'n2',
          title: '灵感草稿',
          content: '第一版内容',
          createdAt: fakeNow,
          updatedAt: fakeNow,
        ),
      );

      final firstSync = await deviceA.syncService.syncNow(config: sharedConfig);
      expect(firstSync.initializedRemote, isTrue);
      expect(firstSync.uploadedCount, 2);

      // 2. 新设备 B 安装后自带一条默认欢迎笔记，通过「换机覆盖恢复」替换为旧设备全部数据
      await deviceB.noteRepo.saveNote(
        Note(
          id: 'welcome-seed',
          title: '欢迎使用羽记',
          content: '默认示例',
          createdAt: fakeNow,
          updatedAt: fakeNow,
        ),
      );

      final connStatus =
          await deviceB.syncService.testConnection(sharedConfig);
      expect(connStatus.hasRemoteSyncFile, isTrue);

      final preview = await deviceB.syncService.previewRestoreFromSyncFile(
        config: sharedConfig,
      );
      expect(preview.noteCount, 2);
      expect(preview.tagCount, 1);

      await deviceB.syncService.applyRestore(
        config: sharedConfig,
        preview: preview,
        mode: RestoreMode.replaceLocal,
      );

      final bNotesAfterRestore = await deviceB.noteRepo.getAllNotes();
      expect(bNotesAfterRestore.map((n) => n.id), containsAll(['n1', 'n2']));
      expect(
        bNotesAfterRestore.any((n) => n.id == 'welcome-seed'),
        isFalse,
      );

      // 3. 刚恢复完成再次同步命中 ETag 快速跳过路径 (不触发 GET / PUT)
      final getsBefore = server.getCount;
      final putsBefore = server.putCount;
      final fastSkip = await deviceB.syncService.syncNow(config: sharedConfig);
      expect(fastSkip.alreadyUpToDate, isTrue);
      expect(server.getCount, getsBefore);
      expect(server.putCount, putsBefore);

      // 4. 双端离线分别编辑同一篇 n1 -> 并发冲突生成保护副本，不丢字
      fakeNow = fakeNow.add(const Duration(minutes: 5));
      await deviceA.noteRepo.saveNote(
        (await deviceA.noteRepo.getNoteById('n1'))!.copyWith(
          content: '设备 A 修改的版本',
          updatedAt: fakeNow,
        ),
      );

      fakeNow = fakeNow.add(const Duration(minutes: 2));
      await deviceB.noteRepo.saveNote(
        (await deviceB.noteRepo.getNoteById('n1'))!.copyWith(
          content: '设备 B 稍晚修改的版本',
          updatedAt: fakeNow,
        ),
      );

      await deviceA.syncService.syncNow(config: sharedConfig);
      final conflictSync =
          await deviceB.syncService.syncNow(config: sharedConfig);
      expect(conflictSync.conflictCopiesCreated, 1);

      // 设备 A 再次同步拉回设备 B 的胜出版本与冲突副本
      await deviceA.syncService.syncNow(config: sharedConfig);

      final aNotes = await deviceA.noteRepo.getAllNotes();
      final bNotes = await deviceB.noteRepo.getAllNotes();
      expect(aNotes.length, 3);
      expect(bNotes.length, 3);
      expect(
        aNotes.any((n) => n.title.contains('（同步冲突副本）')),
        isTrue,
      );
      expect(
        aNotes.firstWhere((n) => n.id == 'n1').content,
        '设备 B 稍晚修改的版本',
      );

      // 5. 设备 A 永久删除 n2 -> 同步后设备 B 也同步永久删除 n2
      fakeNow = fakeNow.add(const Duration(minutes: 5));
      await deviceA.noteRepo.permanentlyDeleteNote('n2');
      final delSyncA = await deviceA.syncService.syncNow(config: sharedConfig);
      expect(delSyncA.deletedRemotelyCount, 1);

      final delSyncB = await deviceB.syncService.syncNow(config: sharedConfig);
      expect(delSyncB.deletedLocallyCount, 1);
      expect(await deviceB.noteRepo.getNoteById('n2'), isNull);
    });

    test('加密快照创建、自动按上限清理旧快照与合并恢复', () async {
      await deviceA.noteRepo.saveNote(
        Note(
          id: 'snap-1',
          title: '第一天笔记',
          content: '内容 1',
          createdAt: fakeNow,
          updatedAt: fakeNow,
        ),
      );

      // 连续创建 3 份快照 (maxBackupSnapshots = 2)，自动清理最早那份
      await deviceA.syncService.createBackupSnapshot(config: sharedConfig);
      fakeNow = fakeNow.add(const Duration(minutes: 1));
      await deviceA.syncService.createBackupSnapshot(config: sharedConfig);
      fakeNow = fakeNow.add(const Duration(minutes: 1));
      final latestSnap =
          await deviceA.syncService.createBackupSnapshot(config: sharedConfig);

      final snapshots = await deviceA.syncService.listSnapshots(sharedConfig);
      expect(snapshots.length, 2);
      expect(snapshots.first.fileName, latestSnap.fileName);

      // 设备 B 已有自己笔记，选择「合并恢复」快照时保留两边笔记
      await deviceB.noteRepo.saveNote(
        Note(
          id: 'b-own',
          title: 'B 独有笔记',
          content: '保留我',
          createdAt: fakeNow,
          updatedAt: fakeNow,
        ),
      );

      final snapPreview =
          await deviceB.syncService.previewRestoreFromSnapshot(
        config: sharedConfig,
        snapshot: snapshots.first,
      );
      await deviceB.syncService.applyRestore(
        config: sharedConfig,
        preview: snapPreview,
        mode: RestoreMode.mergeWithLocal,
      );

      final merged = await deviceB.noteRepo.getAllNotes();
      expect(merged.map((n) => n.id), containsAll(['snap-1', 'b-own']));
    });

    test('同步或恢复更新笔记正文后，待办解析缓存立即失效并反映最新勾选状态', () async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      final container = ProviderContainer(
        overrides: [
          sharedPreferencesProvider.overrideWithValue(prefs),
          appDatabaseProvider.overrideWithValue(deviceA.db),
          noteRepositoryProvider.overrideWithValue(deviceA.noteRepo),
        ],
      );
      addTearDown(container.dispose);

      await deviceA.noteRepo.saveNote(
        Note(
          id: 'todo-sync',
          title: '清单',
          content: '- [ ] 旧待办项',
          createdAt: fakeNow,
          updatedAt: fakeNow,
        ),
      );
      await container.read(activeNotesStreamProvider.future);
      expect(container.read(pendingTodosProvider).length, 1);

      // 模拟云端覆盖把待办改为已完成并新增一项
      await deviceA.noteRepo.replaceAllNotes([
        Note(
          id: 'todo-sync',
          title: '清单',
          content: '- [x] 旧待办项\n- [ ] 云端新增待办',
          createdAt: fakeNow,
          updatedAt: fakeNow.add(const Duration(minutes: 1)),
        ),
      ]);
      await pumpEventQueue();

      final allTodos = container.read(allTodosProvider);
      expect(allTodos.length, 2);
      expect(container.read(completedTodosProvider).single.text, '旧待办项');
      expect(container.read(pendingTodosProvider).single.text, '云端新增待办');
    });
  });

  group('SyncController 状态管理与节流', () {
    test('关闭记住口令时自动清除已存口令并关闭启动自动同步', () async {
      final server = InMemoryWebDavServer();
      final now = DateTime.utc(2026, 12, 7, 12, 0, 0);
      final device = await _FakeDevice.create(server, clock: () => now);
      addTearDown(device.dispose);

      final controller = SyncController(
        service: device.syncService,
        configRepository: device.configRepo,
        nowProvider: () => now,
      );
      await controller.ensureInitialized();

      await controller.saveConfig(
        sharedConfig.copyWith(
          rememberPassphrase: false,
          autoSyncOnStartup: true,
        ),
      );

      expect(controller.state.config.passphrase, isEmpty);
      expect(controller.state.config.autoSyncOnStartup, isFalse);

      final reloaded = await device.configRepo.loadConfig();
      expect(reloaded.passphrase, isEmpty);
      expect(reloaded.rememberPassphrase, isFalse);
      expect(reloaded.autoSyncOnStartup, isFalse);
    });

    test('syncOnStartup 遵守 5 分钟节流，离线异常保持静默不标红', () async {
      final server = InMemoryWebDavServer();
      var clock = DateTime.utc(2026, 12, 7, 12, 0, 0);
      final device = await _FakeDevice.create(server, clock: () => clock);
      addTearDown(device.dispose);

      final controller = SyncController(
        service: device.syncService,
        configRepository: device.configRepo,
        nowProvider: () => clock,
      );
      await controller.ensureInitialized();

      await controller.saveConfig(
        sharedConfig.copyWith(autoSyncOnStartup: true),
      );

      // 首次启动同步成功
      await controller.syncOnStartup();
      expect(server.putCount, 1);
      expect(controller.state.lastSyncedAt, isNotNull);

      // 1 分钟后再次调用被节流拦截
      clock = clock.add(const Duration(minutes: 1));
      await controller.syncOnStartup();
      expect(server.putCount, 1);

      // 6 分钟后网络断开：静默失败且不写入 lastError
      clock = clock.add(const Duration(minutes: 6));
      server.nextError = const SyncNetworkException('离线');
      await controller.syncOnStartup();
      expect(controller.state.isBusy, isFalse);
      expect(controller.state.lastError, isNull);
    });
  });
}
