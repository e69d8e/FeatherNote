import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../features/sync/data/http_webdav_client.dart';
import '../../features/sync/data/shared_prefs_sync_config_repository.dart';
import '../../features/sync/domain/repositories/sync_config_repository.dart';
import '../../features/sync/domain/repositories/webdav_client.dart';
import '../../features/sync/domain/services/sync_crypto_service.dart';
import '../../features/sync/domain/services/sync_service.dart';
import 'database_provider.dart';
import 'shared_preferences_provider.dart';

/// WebDAV 同步配置与基线仓储 Provider
final syncConfigRepositoryProvider = Provider<SyncConfigRepository>((ref) {
  final prefs = ref.watch(sharedPreferencesProvider);
  return SharedPrefsSyncConfigRepository(prefs);
});

/// 轻量 WebDAV HTTP 客户端 Provider
final webDavClientProvider = Provider<WebDavClient>((ref) {
  return HttpWebDavClient();
});

/// 端到端加密服务 Provider
final syncCryptoServiceProvider = Provider<SyncCryptoService>((ref) {
  return const SyncCryptoService();
});

/// WebDAV 加密同步与备份编排服务 Provider
final syncServiceProvider = Provider<SyncService>((ref) {
  return SyncService(
    noteRepository: ref.watch(noteRepositoryProvider),
    tagRepository: ref.watch(tagRepositoryProvider),
    webDavClient: ref.watch(webDavClientProvider),
    configRepository: ref.watch(syncConfigRepositoryProvider),
    cryptoService: ref.watch(syncCryptoServiceProvider),
  );
});
