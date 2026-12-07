import 'dart:convert';
import 'package:crypto/crypto.dart';

/// 常见 WebDAV 服务商预设
enum WebDavPreset {
  jianguoyun(
    label: '坚果云',
    defaultUrl: 'https://dav.jianguoyun.com/dav/',
    urlHint: 'https://dav.jianguoyun.com/dav/',
    passwordHint: '请使用坚果云「安全选项 → 第三方应用管理」生成的应用密码',
  ),
  nextcloud(
    label: 'Nextcloud',
    defaultUrl: '',
    urlHint: 'https://your-host/remote.php/dav/files/用户名/',
    passwordHint: '推荐使用 Nextcloud 账户安全设置中生成的应用密码',
  ),
  infinicloud(
    label: 'InfiniCloud',
    defaultUrl: '',
    urlHint: 'https://xxxx.teracloud.jp/dav/',
    passwordHint: '请使用 InfiniCloud 的 Apps Connection 密码',
  ),
  custom(
    label: '自定义',
    defaultUrl: '',
    urlHint: 'https://example.com/webdav/ 或 NAS 局域网地址',
    passwordHint: 'WebDAV 登录密码或应用专用密码',
  );

  final String label;
  final String defaultUrl;
  final String urlHint;
  final String passwordHint;

  const WebDavPreset({
    required this.label,
    required this.defaultUrl,
    required this.urlHint,
    required this.passwordHint,
  });

  /// 根据服务器地址推断最匹配的预设
  static WebDavPreset detectFromUrl(String url) {
    final lower = url.trim().toLowerCase();
    if (lower.contains('jianguoyun.com')) return WebDavPreset.jianguoyun;
    if (lower.contains('remote.php/dav')) return WebDavPreset.nextcloud;
    if (lower.contains('teracloud.jp') || lower.contains('infinicloud')) {
      return WebDavPreset.infinicloud;
    }
    return WebDavPreset.custom;
  }
}

/// WebDAV 加密同步与备份配置
class WebDavConfig {
  /// 默认远端同步目录名
  static const defaultRemoteDir = 'FeatherNote';

  /// 默认保留云端加密快照数量
  static const defaultMaxSnapshots = 10;

  final String serverUrl;
  final String username;
  final String password;
  final String remoteDir;

  /// 本地保存的端到端加密口令 (关闭 [rememberPassphrase] 时为空，仅在同步时临时输入)
  final String passphrase;

  /// 是否在本地记住加密口令 (开启后支持一键同步与启动自动同步)
  final bool rememberPassphrase;

  /// 是否在应用启动时静默自动同步 (需同时记住加密口令)
  final bool autoSyncOnStartup;

  /// 云端历史快照最大保留数量 (超出后自动清理最早快照)
  final int maxBackupSnapshots;

  const WebDavConfig({
    this.serverUrl = '',
    this.username = '',
    this.password = '',
    this.remoteDir = defaultRemoteDir,
    this.passphrase = '',
    this.rememberPassphrase = true,
    this.autoSyncOnStartup = false,
    this.maxBackupSnapshots = defaultMaxSnapshots,
  });

  /// 规范化后的服务器基础 URL (去掉末尾斜杠)
  String get normalizedServerUrl => normalizeServerUrl(serverUrl);

  /// 规范化后的远端相对目录 (去掉首尾斜杠、折叠重复斜杠)
  String get normalizedRemoteDir => normalizeRemoteDir(remoteDir);

  /// WebDAV 连接参数是否完整
  bool get isServerConfigured =>
      normalizedServerUrl.isNotEmpty &&
      username.trim().isNotEmpty &&
      password.isNotEmpty;

  /// 是否已完成基本配置 (若不记住口令，则只要服务端配置完整即视为已配置)
  bool get isConfigured =>
      isServerConfigured && (!rememberPassphrase || passphrase.isNotEmpty);

  /// 是否满足静默自动同步条件
  bool get canAutoSync =>
      isServerConfigured && autoSyncOnStartup && passphrase.isNotEmpty;

  /// 当前服务器+账号+目录的作用域指纹，切换账号或目录时用于识别旧同步基线失效
  String get scopeKey {
    final raw =
        '${normalizedServerUrl.toLowerCase()}|${username.trim()}|$normalizedRemoteDir';
    return sha256.convert(utf8.encode(raw)).toString();
  }

  /// 规范化服务器地址
  static String normalizeServerUrl(String raw) {
    var value = raw.trim();
    while (value.endsWith('/')) {
      value = value.substring(0, value.length - 1);
    }
    return value;
  }

  /// 规范化远端相对目录路径
  static String normalizeRemoteDir(String raw) {
    final segments = raw
        .trim()
        .replaceAll('\\', '/')
        .split('/')
        .map((s) => s.trim())
        .where((s) => s.isNotEmpty && s != '.' && s != '..')
        .toList();
    return segments.join('/');
  }

  /// 校验服务器 URL 是否为合法的 http/https 地址
  static String? validateServerUrl(String raw) {
    final normalized = normalizeServerUrl(raw);
    if (normalized.isEmpty) return '请输入 WebDAV 服务器地址';
    final uri = Uri.tryParse(normalized);
    if (uri == null || !uri.hasAuthority || uri.host.isEmpty) {
      return '服务器地址格式无效，请输入完整 URL（如 https://dav.jianguoyun.com/dav/）';
    }
    final scheme = uri.scheme.toLowerCase();
    if (scheme != 'http' && scheme != 'https') {
      return '仅支持 http:// 或 https:// 开头的 WebDAV 地址';
    }
    return null;
  }

  WebDavConfig copyWith({
    String? serverUrl,
    String? username,
    String? password,
    String? remoteDir,
    String? passphrase,
    bool? rememberPassphrase,
    bool? autoSyncOnStartup,
    int? maxBackupSnapshots,
  }) {
    return WebDavConfig(
      serverUrl: serverUrl ?? this.serverUrl,
      username: username ?? this.username,
      password: password ?? this.password,
      remoteDir: remoteDir ?? this.remoteDir,
      passphrase: passphrase ?? this.passphrase,
      rememberPassphrase: rememberPassphrase ?? this.rememberPassphrase,
      autoSyncOnStartup: autoSyncOnStartup ?? this.autoSyncOnStartup,
      maxBackupSnapshots: maxBackupSnapshots ?? this.maxBackupSnapshots,
    );
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is WebDavConfig &&
        other.serverUrl == serverUrl &&
        other.username == username &&
        other.password == password &&
        other.remoteDir == remoteDir &&
        other.passphrase == passphrase &&
        other.rememberPassphrase == rememberPassphrase &&
        other.autoSyncOnStartup == autoSyncOnStartup &&
        other.maxBackupSnapshots == maxBackupSnapshots;
  }

  @override
  int get hashCode => Object.hash(
        serverUrl,
        username,
        password,
        remoteDir,
        passphrase,
        rememberPassphrase,
        autoSyncOnStartup,
        maxBackupSnapshots,
      );
}
