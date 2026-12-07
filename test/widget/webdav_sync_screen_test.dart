import 'dart:typed_data';

import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:feathernote/core/database/app_database.dart';
import 'package:feathernote/core/providers/database_provider.dart';
import 'package:feathernote/core/providers/shared_preferences_provider.dart';
import 'package:feathernote/core/providers/sync_provider.dart';
import 'package:feathernote/features/notes/data/repositories/drift_note_repository.dart';
import 'package:feathernote/features/notes/domain/models/note.dart';
import 'package:feathernote/features/sync/domain/models/webdav_config.dart';
import 'package:feathernote/features/sync/domain/repositories/webdav_client.dart';
import 'package:feathernote/features/sync/domain/services/sync_crypto_service.dart';
import 'package:feathernote/features/sync/presentation/screens/webdav_sync_screen.dart';
import 'package:feathernote/features/tags/data/repositories/drift_tag_repository.dart';

class _WidgetFakeWebDavClient implements WebDavClient {
  final Map<String, Uint8List> files = {};

  @override
  Future<void> testConnection(WebDavConfig config) async {}

  @override
  Future<void> ensureDirectory(WebDavConfig config, {String? subPath}) async {}

  @override
  Future<WebDavResource?> statFile(
    WebDavConfig config,
    String relativePath,
  ) async {
    final data = files[relativePath];
    if (data == null) return null;
    return WebDavResource(
      name: relativePath.split('/').last,
      relativePath: relativePath,
      isDirectory: false,
      sizeBytes: data.length,
      lastModified: DateTime.now().toUtc(),
      etag: '"etag-1"',
    );
  }

  @override
  Future<WebDavFileData?> getFile(
    WebDavConfig config,
    String relativePath,
  ) async {
    final data = files[relativePath];
    if (data == null) return null;
    return WebDavFileData(
      bytes: data,
      etag: '"etag-1"',
      lastModified: DateTime.now().toUtc(),
    );
  }

  @override
  Future<String?> putFile(
    WebDavConfig config,
    String relativePath,
    Uint8List bytes,
  ) async {
    files[relativePath] = Uint8List.fromList(bytes);
    return '"etag-1"';
  }

  @override
  Future<List<WebDavResource>> listDirectory(
    WebDavConfig config, {
    String? subPath,
  }) async {
    final prefix = (subPath == null || subPath.isEmpty) ? '' : '$subPath/';
    return files.entries
        .where((e) => e.key.startsWith(prefix))
        .map(
          (e) => WebDavResource(
            name: e.key.substring(prefix.length),
            relativePath: e.key,
            isDirectory: false,
            sizeBytes: e.value.length,
            lastModified: DateTime.now().toUtc(),
          ),
        )
        .toList();
  }

  @override
  Future<void> deleteFile(WebDavConfig config, String relativePath) async {
    files.remove(relativePath);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('WebDavSyncScreen 配置、测试连接、立即同步、创建快照与换机恢复完整交互', (tester) async {
    tester.view.physicalSize = const Size(900, 1400);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    final noteRepo = DriftNoteRepository(db);
    final tagRepo = DriftTagRepository(db);
    final fakeClient = _WidgetFakeWebDavClient();

    addTearDown(() async {
      await db.close();
    });

    final now = DateTime.now();
    await noteRepo.saveNote(
      Note(
        id: 'ui-n1',
        title: '测试笔记',
        content: '同步验证内容',
        tags: ['同步'],
        createdAt: now,
        updatedAt: now,
      ),
    );

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          sharedPreferencesProvider.overrideWithValue(prefs),
          appDatabaseProvider.overrideWithValue(db),
          noteRepositoryProvider.overrideWithValue(noteRepo),
          tagRepositoryProvider.overrideWithValue(tagRepo),
          webDavClientProvider.overrideWithValue(fakeClient),
          syncCryptoServiceProvider.overrideWithValue(
            const SyncCryptoService(pbkdf2Iterations: 1000, useIsolate: false),
          ),
        ],
        child: const MaterialApp(home: WebDavSyncScreen()),
      ),
    );
    await tester.pumpAndSettle();

    // 选择「坚果云」预设自动填充服务器地址
    await tester.tap(find.widgetWithText(ChoiceChip, '坚果云'));
    await tester.pumpAndSettle();

    // 填写账号、密码与加密口令
    await tester.enterText(
      find.widgetWithText(TextField, '账号 / 用户名'),
      'test@jianguoyun.com',
    );
    await tester.enterText(
      find.widgetWithText(TextField, '密码 / 应用密码'),
      'app-pwd-xyz',
    );
    await tester.enterText(
      find.widgetWithText(TextField, '端到端加密口令'),
      'master-passphrase',
    );
    await tester.pumpAndSettle();

    // 测试连接
    await tester.ensureVisible(find.text('测试连接'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('测试连接'));
    await tester.pumpAndSettle();
    expect(find.textContaining('连接成功'), findsWidgets);

    // 立即同步
    await tester.ensureVisible(find.text('立即同步'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('立即同步'));
    await tester.pumpAndSettle();
    expect(fakeClient.files.containsKey('sync-v1.fnenc'), isTrue);

    // 创建加密快照
    await tester.ensureVisible(find.text('创建加密快照'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('创建加密快照'));
    await tester.pumpAndSettle();
    expect(
      fakeClient.files.keys.any((k) => k.startsWith('backups/feathernote-')),
      isTrue,
    );

    // 快照列表展示恢复按钮，点击弹出换机覆盖/合并确认框
    await tester.ensureVisible(find.text('恢复'));
    await tester.pumpAndSettle();
    expect(find.text('恢复'), findsOneWidget);

    await tester.tap(find.text('恢复'));
    await tester.pumpAndSettle();
    expect(find.text('确认从云端恢复'), findsOneWidget);
    expect(find.textContaining('覆盖本机数据'), findsOneWidget);
    expect(find.textContaining('与本机数据合并'), findsOneWidget);

    await tester.tap(find.text('确认覆盖恢复'));
    await tester.pumpAndSettle();
    expect(find.text('确认从云端恢复'), findsNothing);
    expect((await noteRepo.getAllNotes()).single.id, 'ui-n1');
  });
}
