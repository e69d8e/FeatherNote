import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

import '../domain/models/sync_manifest.dart';
import '../domain/models/webdav_config.dart';
import '../domain/repositories/sync_config_repository.dart';

/// 基于 SharedPreferences 的 WebDAV 配置与本地同步基线仓储
///
/// 说明：WebDAV 连接凭据仅保存在当前设备的应用私有沙盒存储中，
/// 不会随 JSON 备份导出；用户也可关闭「记住加密口令」使口令不落盘。
class SharedPrefsSyncConfigRepository implements SyncConfigRepository {
  final SharedPreferences _prefs;
  static const _uuid = Uuid();

  static const _keyServerUrl = 'feathernote_webdav_url';
  static const _keyUsername = 'feathernote_webdav_username';
  static const _keyPassword = 'feathernote_webdav_password';
  static const _keyRemoteDir = 'feathernote_webdav_remote_dir';
  static const _keyPassphrase = 'feathernote_webdav_passphrase';
  static const _keyRememberPassphrase = 'feathernote_webdav_remember_passphrase';
  static const _keyAutoSyncOnStartup = 'feathernote_webdav_auto_sync';
  static const _keyMaxSnapshots = 'feathernote_webdav_max_snapshots';
  static const _keyManifest = 'feathernote_webdav_manifest_v1';
  static const _keyDeviceId = 'feathernote_sync_device_id';
  static const _keyLastAutoSyncMs = 'feathernote_webdav_last_auto_sync_ms';

  SharedPrefsSyncConfigRepository(this._prefs);

  @override
  Future<WebDavConfig> loadConfig() async {
    final remember = _prefs.getBool(_keyRememberPassphrase) ?? true;
    final maxSnapshots =
        _prefs.getInt(_keyMaxSnapshots) ?? WebDavConfig.defaultMaxSnapshots;
    return WebDavConfig(
      serverUrl: _prefs.getString(_keyServerUrl) ?? '',
      username: _prefs.getString(_keyUsername) ?? '',
      password: _prefs.getString(_keyPassword) ?? '',
      remoteDir: _prefs.getString(_keyRemoteDir) ?? WebDavConfig.defaultRemoteDir,
      passphrase: remember ? (_prefs.getString(_keyPassphrase) ?? '') : '',
      rememberPassphrase: remember,
      autoSyncOnStartup: _prefs.getBool(_keyAutoSyncOnStartup) ?? false,
      maxBackupSnapshots: maxSnapshots.clamp(1, 50),
    );
  }

  @override
  Future<void> saveConfig(WebDavConfig config) async {
    await _prefs.setString(_keyServerUrl, config.normalizedServerUrl);
    await _prefs.setString(_keyUsername, config.username.trim());
    await _prefs.setString(_keyPassword, config.password);
    await _prefs.setString(_keyRemoteDir, config.normalizedRemoteDir);
    await _prefs.setBool(_keyRememberPassphrase, config.rememberPassphrase);
    if (config.rememberPassphrase) {
      await _prefs.setString(_keyPassphrase, config.passphrase);
    } else {
      await _prefs.remove(_keyPassphrase);
    }
    // 不记住口令时无法静默自动同步，自动同步开关保持一致
    await _prefs.setBool(
      _keyAutoSyncOnStartup,
      config.rememberPassphrase ? config.autoSyncOnStartup : false,
    );
    await _prefs.setInt(
      _keyMaxSnapshots,
      config.maxBackupSnapshots.clamp(1, 50),
    );
  }

  @override
  Future<void> clearConfig() async {
    await _prefs.remove(_keyServerUrl);
    await _prefs.remove(_keyUsername);
    await _prefs.remove(_keyPassword);
    await _prefs.remove(_keyRemoteDir);
    await _prefs.remove(_keyPassphrase);
    await _prefs.remove(_keyRememberPassphrase);
    await _prefs.remove(_keyAutoSyncOnStartup);
    await _prefs.remove(_keyMaxSnapshots);
    await _prefs.remove(_keyManifest);
    await _prefs.remove(_keyLastAutoSyncMs);
  }

  @override
  Future<SyncManifest?> loadManifest() async {
    final raw = _prefs.getString(_keyManifest);
    if (raw == null || raw.isEmpty) return null;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic>) return null;
      return SyncManifest.fromJson(decoded);
    } catch (_) {
      return null;
    }
  }

  @override
  Future<void> saveManifest(SyncManifest manifest) async {
    await _prefs.setString(_keyManifest, jsonEncode(manifest.toJson()));
  }

  @override
  Future<void> clearManifest() async {
    await _prefs.remove(_keyManifest);
  }

  @override
  Future<String> getOrCreateDeviceId() async {
    final existing = _prefs.getString(_keyDeviceId);
    if (existing != null && existing.isNotEmpty) return existing;
    final generated = _uuid.v4();
    await _prefs.setString(_keyDeviceId, generated);
    return generated;
  }

  @override
  Future<DateTime?> getLastAutoSyncAttempt() async {
    final ms = _prefs.getInt(_keyLastAutoSyncMs);
    if (ms == null) return null;
    return DateTime.fromMillisecondsSinceEpoch(ms, isUtc: true);
  }

  @override
  Future<void> markAutoSyncAttempt(DateTime time) async {
    await _prefs.setInt(_keyLastAutoSyncMs, time.toUtc().millisecondsSinceEpoch);
  }
}
