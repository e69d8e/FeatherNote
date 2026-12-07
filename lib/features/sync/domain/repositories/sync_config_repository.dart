import '../models/sync_manifest.dart';
import '../models/webdav_config.dart';

/// WebDAV 同步配置与本地同步基线持久化接口
abstract class SyncConfigRepository {
  /// 读取已保存的 WebDAV 配置
  Future<WebDavConfig> loadConfig();

  /// 保存 WebDAV 配置
  Future<void> saveConfig(WebDavConfig config);

  /// 清除所有 WebDAV 配置与本地同步基线
  Future<void> clearConfig();

  /// 读取上次成功同步的本地基线
  Future<SyncManifest?> loadManifest();

  /// 保存上次成功同步的本地基线
  Future<void> saveManifest(SyncManifest manifest);

  /// 清除本地同步基线 (下次同步将按首次全量合并处理)
  Future<void> clearManifest();

  /// 获取或生成当前设备的稳定匿名标识 (仅写入加密载荷内用于诊断)
  Future<String> getOrCreateDeviceId();

  /// 读取上次启动自动同步尝试时间 (用于节流)
  Future<DateTime?> getLastAutoSyncAttempt();

  /// 记录启动自动同步尝试时间
  Future<void> markAutoSyncAttempt(DateTime time);
}
