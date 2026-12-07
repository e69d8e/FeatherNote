import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/providers/sync_provider.dart';
import '../../domain/models/sync_result.dart';
import '../../domain/models/sync_snapshot.dart';
import '../../domain/models/webdav_config.dart';
import '../../domain/repositories/sync_config_repository.dart';
import '../../domain/services/sync_service.dart';

/// 当前正在执行的 WebDAV 活动类型
enum SyncActivity {
  idle,
  testing,
  syncing,
  backingUp,
  loadingSnapshots,
  restoring,
}

/// WebDAV 加密同步界面与全局状态
class SyncState {
  final WebDavConfig config;
  final bool initialized;
  final SyncActivity activity;
  final DateTime? lastSyncedAt;
  final String? lastMessage;
  final String? lastError;
  final WebDavConnectionStatus? connectionStatus;
  final List<SyncSnapshot> snapshots;
  final bool snapshotsLoaded;

  const SyncState({
    this.config = const WebDavConfig(),
    this.initialized = false,
    this.activity = SyncActivity.idle,
    this.lastSyncedAt,
    this.lastMessage,
    this.lastError,
    this.connectionStatus,
    this.snapshots = const [],
    this.snapshotsLoaded = false,
  });

  bool get isBusy => activity != SyncActivity.idle;

  SyncState copyWith({
    WebDavConfig? config,
    bool? initialized,
    SyncActivity? activity,
    DateTime? lastSyncedAt,
    bool clearLastSyncedAt = false,
    String? lastMessage,
    bool clearLastMessage = false,
    String? lastError,
    bool clearLastError = false,
    WebDavConnectionStatus? connectionStatus,
    bool clearConnectionStatus = false,
    List<SyncSnapshot>? snapshots,
    bool? snapshotsLoaded,
  }) {
    return SyncState(
      config: config ?? this.config,
      initialized: initialized ?? this.initialized,
      activity: activity ?? this.activity,
      lastSyncedAt:
          clearLastSyncedAt ? null : (lastSyncedAt ?? this.lastSyncedAt),
      lastMessage: clearLastMessage ? null : (lastMessage ?? this.lastMessage),
      lastError: clearLastError ? null : (lastError ?? this.lastError),
      connectionStatus: clearConnectionStatus
          ? null
          : (connectionStatus ?? this.connectionStatus),
      snapshots: snapshots ?? this.snapshots,
      snapshotsLoaded: snapshotsLoaded ?? this.snapshotsLoaded,
    );
  }
}

/// WebDAV 同步与备份状态控制器
class SyncController extends StateNotifier<SyncState> {
  /// 启动自动同步最小间隔，避免短时间反复切换产生多余请求
  static const autoSyncMinInterval = Duration(minutes: 5);

  final SyncService service;
  final SyncConfigRepository configRepository;
  final DateTime Function() _nowProvider;

  late final Future<void> _initFuture;

  SyncController({
    required this.service,
    required this.configRepository,
    DateTime Function()? nowProvider,
  })  : _nowProvider = nowProvider ?? DateTime.now,
        super(const SyncState()) {
    _initFuture = _loadInitial();
  }

  /// 等待初始化配置加载完成
  Future<void> ensureInitialized() => _initFuture;

  Future<void> _loadInitial() async {
    try {
      final config = await configRepository.loadConfig();
      final manifest = await configRepository.loadManifest();
      final validLastSync =
          manifest != null && manifest.scopeKey == config.scopeKey
              ? manifest.lastSyncedAt.toLocal()
              : null;
      if (mounted) {
        state = state.copyWith(
          config: config,
          initialized: true,
          lastSyncedAt: validLastSync,
        );
      }
    } catch (_) {
      if (mounted) {
        state = state.copyWith(initialized: true);
      }
    }
  }

  /// 保存 WebDAV 配置
  Future<void> saveConfig(WebDavConfig config) async {
    final normalized = config.copyWith(
      serverUrl: config.normalizedServerUrl,
      username: config.username.trim(),
      remoteDir: config.normalizedRemoteDir,
      passphrase: config.rememberPassphrase ? config.passphrase : '',
      autoSyncOnStartup:
          config.rememberPassphrase ? config.autoSyncOnStartup : false,
      maxBackupSnapshots: config.maxBackupSnapshots.clamp(1, 50),
    );

    final scopeChanged = normalized.scopeKey != state.config.scopeKey;
    await configRepository.saveConfig(normalized);
    if (scopeChanged) {
      await configRepository.clearManifest();
    }

    if (mounted) {
      state = state.copyWith(
        config: normalized,
        clearLastError: true,
        clearLastSyncedAt: scopeChanged,
        clearConnectionStatus: scopeChanged,
        snapshots: scopeChanged ? const [] : state.snapshots,
        snapshotsLoaded: scopeChanged ? false : state.snapshotsLoaded,
      );
    }
  }

  /// 清除所有本地 WebDAV 配置与同步基线
  Future<void> clearConfig() async {
    await configRepository.clearConfig();
    if (mounted) {
      state = const SyncState(initialized: true);
    }
  }

  /// 重置本地同步基线 (下次同步按全量双向合并执行)
  Future<void> resetBaseline() async {
    await configRepository.clearManifest();
    if (mounted) {
      state = state.copyWith(
        clearLastSyncedAt: true,
        lastMessage: '已重置同步基线，下次同步将全量合并云端与本地数据',
        clearLastError: true,
      );
    }
  }

  /// 测试连接并顺带拉取快照列表
  Future<WebDavConnectionStatus> testConnection(WebDavConfig config) async {
    _ensureNotBusy();
    state = state.copyWith(
      activity: SyncActivity.testing,
      clearLastError: true,
    );
    try {
      final status = await service.testConnection(config);
      List<SyncSnapshot> snapshots = state.snapshots;
      var snapshotsLoaded = state.snapshotsLoaded;
      try {
        snapshots = await service.listSnapshots(config);
        snapshotsLoaded = true;
      } catch (_) {}

      if (mounted) {
        state = state.copyWith(
          activity: SyncActivity.idle,
          connectionStatus: status,
          snapshots: snapshots,
          snapshotsLoaded: snapshotsLoaded,
          lastMessage: status.hasRemoteSyncFile
              ? '连接成功：已发现云端加密同步数据'
              : '连接成功：云端暂无同步数据，点击「立即同步」即可首次上传',
        );
      }
      return status;
    } catch (e) {
      final msg = _formatError(e);
      if (mounted) {
        state = state.copyWith(
          activity: SyncActivity.idle,
          lastError: msg,
        );
      }
      rethrow;
    }
  }

  /// 执行手动双向加密同步 (或用本机覆盖云端)
  Future<SyncSummary> syncNow({
    WebDavConfig? configOverride,
    String? passphraseOverride,
    bool overwriteRemote = false,
  }) async {
    _ensureNotBusy();
    final targetConfig = configOverride ?? state.config;
    state = state.copyWith(
      activity: SyncActivity.syncing,
      clearLastError: true,
    );
    try {
      final summary = await service.syncNow(
        config: targetConfig,
        passphraseOverride: passphraseOverride,
        overwriteRemote: overwriteRemote,
      );
      if (mounted) {
        state = state.copyWith(
          activity: SyncActivity.idle,
          lastSyncedAt: summary.syncedAt.toLocal(),
          lastMessage: overwriteRemote
              ? '已用本机数据加密覆盖云端（${summary.totalNotes} 条笔记、${summary.totalTags} 个标签）'
              : summary.summaryMessage,
          clearLastError: true,
        );
      }
      return summary;
    } catch (e) {
      final msg = _formatError(e);
      if (mounted) {
        state = state.copyWith(
          activity: SyncActivity.idle,
          lastError: msg,
        );
      }
      rethrow;
    }
  }

  /// 启动静默自动同步：仅在开启开关且记住口令时运行，受节流控制，离线失败不打扰用户
  Future<void> syncOnStartup() async {
    await ensureInitialized();
    if (!mounted || state.isBusy) return;
    final config = state.config;
    if (!config.canAutoSync) return;

    final now = _nowProvider().toUtc();
    final lastAttempt = await configRepository.getLastAutoSyncAttempt();
    if (lastAttempt != null && now.difference(lastAttempt) < autoSyncMinInterval) {
      return;
    }

    await configRepository.markAutoSyncAttempt(now);
    state = state.copyWith(activity: SyncActivity.syncing);
    try {
      final summary = await service.syncNow(config: config);
      if (mounted) {
        state = state.copyWith(
          activity: SyncActivity.idle,
          lastSyncedAt: summary.syncedAt.toLocal(),
          lastMessage: summary.summaryMessage,
          clearLastError: true,
        );
      }
    } catch (_) {
      // 离线优先原则：启动自动同步失败保持静默，不弹窗也不标红打扰写作
      if (mounted) {
        state = state.copyWith(activity: SyncActivity.idle);
      }
    }
  }

  /// 创建加密备份快照并刷新列表
  Future<SyncSnapshot> createBackupSnapshot({
    WebDavConfig? configOverride,
    String? passphraseOverride,
  }) async {
    _ensureNotBusy();
    final targetConfig = configOverride ?? state.config;
    state = state.copyWith(
      activity: SyncActivity.backingUp,
      clearLastError: true,
    );
    try {
      final created = await service.createBackupSnapshot(
        config: targetConfig,
        passphraseOverride: passphraseOverride,
      );
      List<SyncSnapshot> updatedList;
      try {
        updatedList = await service.listSnapshots(targetConfig);
      } catch (_) {
        updatedList = [created, ...state.snapshots];
      }
      if (mounted) {
        state = state.copyWith(
          activity: SyncActivity.idle,
          snapshots: updatedList,
          snapshotsLoaded: true,
          lastMessage: '已创建加密快照 ${created.fileName} (${created.formattedSize})',
          clearLastError: true,
        );
      }
      return created;
    } catch (e) {
      final msg = _formatError(e);
      if (mounted) {
        state = state.copyWith(
          activity: SyncActivity.idle,
          lastError: msg,
        );
      }
      rethrow;
    }
  }

  /// 刷新云端历史快照列表
  Future<List<SyncSnapshot>> refreshSnapshots({
    WebDavConfig? configOverride,
  }) async {
    _ensureNotBusy();
    final targetConfig = configOverride ?? state.config;
    state = state.copyWith(
      activity: SyncActivity.loadingSnapshots,
      clearLastError: true,
    );
    try {
      final list = await service.listSnapshots(targetConfig);
      if (mounted) {
        state = state.copyWith(
          activity: SyncActivity.idle,
          snapshots: list,
          snapshotsLoaded: true,
        );
      }
      return list;
    } catch (e) {
      final msg = _formatError(e);
      if (mounted) {
        state = state.copyWith(
          activity: SyncActivity.idle,
          lastError: msg,
        );
      }
      rethrow;
    }
  }

  /// 删除指定云端快照
  Future<void> deleteSnapshot(
    SyncSnapshot snapshot, {
    WebDavConfig? configOverride,
  }) async {
    _ensureNotBusy();
    final targetConfig = configOverride ?? state.config;
    state = state.copyWith(
      activity: SyncActivity.loadingSnapshots,
      clearLastError: true,
    );
    try {
      await service.deleteSnapshot(targetConfig, snapshot);
      final remaining = state.snapshots
          .where((s) => s.remotePath != snapshot.remotePath)
          .toList();
      if (mounted) {
        state = state.copyWith(
          activity: SyncActivity.idle,
          snapshots: remaining,
          lastMessage: '已删除云端快照 ${snapshot.fileName}',
        );
      }
    } catch (e) {
      final msg = _formatError(e);
      if (mounted) {
        state = state.copyWith(
          activity: SyncActivity.idle,
          lastError: msg,
        );
      }
      rethrow;
    }
  }

  /// 下载并解密云端主同步文件用于恢复确认
  Future<RestorePreview> previewRestoreFromSyncFile({
    WebDavConfig? configOverride,
    String? passphraseOverride,
  }) async {
    _ensureNotBusy();
    final targetConfig = configOverride ?? state.config;
    state = state.copyWith(
      activity: SyncActivity.restoring,
      clearLastError: true,
    );
    try {
      final preview = await service.previewRestoreFromSyncFile(
        config: targetConfig,
        passphraseOverride: passphraseOverride,
      );
      if (mounted) {
        state = state.copyWith(activity: SyncActivity.idle);
      }
      return preview;
    } catch (e) {
      final msg = _formatError(e);
      if (mounted) {
        state = state.copyWith(
          activity: SyncActivity.idle,
          lastError: msg,
        );
      }
      rethrow;
    }
  }

  /// 下载并解密指定快照用于恢复确认
  Future<RestorePreview> previewRestoreFromSnapshot(
    SyncSnapshot snapshot, {
    WebDavConfig? configOverride,
    String? passphraseOverride,
  }) async {
    _ensureNotBusy();
    final targetConfig = configOverride ?? state.config;
    state = state.copyWith(
      activity: SyncActivity.restoring,
      clearLastError: true,
    );
    try {
      final preview = await service.previewRestoreFromSnapshot(
        config: targetConfig,
        snapshot: snapshot,
        passphraseOverride: passphraseOverride,
      );
      if (mounted) {
        state = state.copyWith(activity: SyncActivity.idle);
      }
      return preview;
    } catch (e) {
      final msg = _formatError(e);
      if (mounted) {
        state = state.copyWith(
          activity: SyncActivity.idle,
          lastError: msg,
        );
      }
      rethrow;
    }
  }

  /// 应用恢复结果到本地数据库
  Future<SyncSummary> applyRestore(
    RestorePreview preview,
    RestoreMode mode, {
    WebDavConfig? configOverride,
  }) async {
    _ensureNotBusy();
    final targetConfig = configOverride ?? state.config;
    state = state.copyWith(
      activity: SyncActivity.restoring,
      clearLastError: true,
    );
    try {
      final summary = await service.applyRestore(
        config: targetConfig,
        preview: preview,
        mode: mode,
      );
      if (mounted) {
        final msg = mode == RestoreMode.replaceLocal
            ? '已用云端数据覆盖本机：还原 ${summary.totalNotes} 条笔记、${summary.totalTags} 个标签'
            : '已合并恢复：新增/更新 ${summary.downloadedCount} 条笔记'
                '${summary.conflictCopiesCreated > 0 ? '，保留 ${summary.conflictCopiesCreated} 条冲突副本' : ''}';
        state = state.copyWith(
          activity: SyncActivity.idle,
          lastSyncedAt: mode == RestoreMode.replaceLocal
              ? summary.syncedAt.toLocal()
              : state.lastSyncedAt,
          lastMessage: msg,
          clearLastError: true,
        );
      }
      return summary;
    } catch (e) {
      final msg = _formatError(e);
      if (mounted) {
        state = state.copyWith(
          activity: SyncActivity.idle,
          lastError: msg,
        );
      }
      rethrow;
    }
  }

  void _ensureNotBusy() {
    if (state.isBusy) {
      throw const SyncException('当前有同步任务正在进行，请稍候');
    }
  }

  static String _formatError(Object error) {
    if (error is SyncException) return error.message;
    return error.toString();
  }
}

/// WebDAV 同步 StateNotifierProvider
final syncControllerProvider =
    StateNotifierProvider<SyncController, SyncState>((ref) {
  return SyncController(
    service: ref.watch(syncServiceProvider),
    configRepository: ref.watch(syncConfigRepositoryProvider),
  );
});
