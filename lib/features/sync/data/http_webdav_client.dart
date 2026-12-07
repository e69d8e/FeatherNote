import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:xml/xml.dart';

import '../domain/models/sync_result.dart';
import '../domain/models/webdav_config.dart';
import '../domain/repositories/webdav_client.dart';

/// 基于 package:http + package:xml 的轻量跨平台 WebDAV 客户端
///
/// 兼容坚果云、Nextcloud、OwnCloud、InfiniCloud、Alist、群晖 NAS 与常见自建 WebDAV，
/// 不依赖 dart:io，可在 Android / iOS / macOS / Windows / Linux / Web 全平台运行。
class HttpWebDavClient implements WebDavClient {
  HttpWebDavClient({
    http.Client? client,
    this.requestTimeout = const Duration(seconds: 20),
  }) : _client = client ?? http.Client();

  static const _userAgent = 'FeatherNote-WebDAV/1.2';

  static const _propfindBody =
      '<?xml version="1.0" encoding="utf-8"?>'
      '<d:propfind xmlns:d="DAV:">'
      '<d:prop>'
      '<d:resourcetype/>'
      '<d:getcontentlength/>'
      '<d:getlastmodified/>'
      '<d:getetag/>'
      '</d:prop>'
      '</d:propfind>';

  final http.Client _client;
  final Duration requestTimeout;

  @override
  Future<void> testConnection(WebDavConfig config) async {
    _validateConfig(config);
    final baseUri = _buildUri(config, includeRemoteDir: false, trailingSlash: true);
    final response = await _send(
      method: 'PROPFIND',
      uri: baseUri,
      config: config,
      extraHeaders: const {
        'Depth': '0',
        'Content-Type': 'application/xml; charset=utf-8',
      },
      body: utf8.encode(_propfindBody),
    );

    final code = response.statusCode;
    if (code == 200 || code == 204 || code == 207) {
      return;
    }
    _throwForStatus(code, context: '连接测试');
  }

  @override
  Future<void> ensureDirectory(WebDavConfig config, {String? subPath}) async {
    _validateConfig(config);
    final dirSegments = _splitSegments(config.normalizedRemoteDir);
    final subSegments = subPath != null ? _splitSegments(subPath) : const <String>[];
    final allSegments = [...dirSegments, ...subSegments];

    // 未配置子目录时直接使用服务器根目录，不对根目录调用 MKCOL (坚果云 /dav/ 会拒绝对根 MKCOL)
    if (allSegments.isEmpty) return;

    final prefix = <String>[];
    for (final segment in allSegments) {
      prefix.add(segment);
      final uri = _buildUriFromExtraSegments(
        config,
        prefix,
        trailingSlash: true,
      );

      // 先探测目录是否已存在，已存在时直接跳过 MKCOL，减少限流与兼容性问题
      final stat = await _send(
        method: 'PROPFIND',
        uri: uri,
        config: config,
        extraHeaders: const {
          'Depth': '0',
          'Content-Type': 'application/xml; charset=utf-8',
        },
        body: utf8.encode(_propfindBody),
      );

      if (stat.statusCode == 200 || stat.statusCode == 207) {
        continue;
      }
      if (stat.statusCode == 401 || stat.statusCode == 403) {
        _throwForStatus(stat.statusCode, context: '检查远端目录');
      }

      if (stat.statusCode == 404) {
        final mkcol = await _send(
          method: 'MKCOL',
          uri: uri,
          config: config,
        );
        final mkCode = mkcol.statusCode;
        if (mkCode == 200 || mkCode == 201 || mkCode == 204 || mkCode == 405) {
          continue;
        }
        _throwForStatus(mkCode, context: '创建远端目录「${prefix.join('/')}」');
      } else {
        _throwForStatus(stat.statusCode, context: '检查远端目录');
      }
    }
  }

  @override
  Future<WebDavResource?> statFile(
    WebDavConfig config,
    String relativePath,
  ) async {
    _validateConfig(config);
    final uri = _buildUri(config, relativePath: relativePath);
    final response = await _send(
      method: 'PROPFIND',
      uri: uri,
      config: config,
      extraHeaders: const {
        'Depth': '0',
        'Content-Type': 'application/xml; charset=utf-8',
      },
      body: utf8.encode(_propfindBody),
    );

    final code = response.statusCode;
    if (code == 404) return null;
    if (code == 207) {
      final parsed = parsePropfindXml(
        utf8.decode(response.bodyBytes, allowMalformed: true),
        requestPath: uri.path,
        includeSelf: true,
        relativePrefix: _parentDir(relativePath),
      );
      if (parsed.isNotEmpty) {
        final item = parsed.first;
        return WebDavResource(
          name: item.name.isNotEmpty ? item.name : _fileName(relativePath),
          relativePath: relativePath,
          isDirectory: item.isDirectory,
          sizeBytes: item.sizeBytes,
          lastModified: item.lastModified,
          etag: item.etag ?? _cleanEtag(response.headers['etag']),
        );
      }
      return WebDavResource(
        name: _fileName(relativePath),
        relativePath: relativePath,
        isDirectory: false,
        etag: _cleanEtag(response.headers['etag']),
      );
    }
    if (code == 200) {
      return WebDavResource(
        name: _fileName(relativePath),
        relativePath: relativePath,
        isDirectory: false,
        sizeBytes: int.tryParse(response.headers['content-length'] ?? '') ?? 0,
        lastModified: parseWebDavDate(response.headers['last-modified']),
        etag: _cleanEtag(response.headers['etag']),
      );
    }
    _throwForStatus(code, context: '读取远端文件状态');
  }

  @override
  Future<WebDavFileData?> getFile(
    WebDavConfig config,
    String relativePath,
  ) async {
    _validateConfig(config);
    final uri = _buildUri(config, relativePath: relativePath);
    final response = await _send(
      method: 'GET',
      uri: uri,
      config: config,
    );

    final code = response.statusCode;
    if (code == 404) return null;
    if (code == 200) {
      return WebDavFileData(
        bytes: response.bodyBytes,
        etag: _cleanEtag(response.headers['etag']),
        lastModified: parseWebDavDate(response.headers['last-modified']),
      );
    }
    _throwForStatus(code, context: '下载云端文件');
  }

  @override
  Future<String?> putFile(
    WebDavConfig config,
    String relativePath,
    Uint8List bytes,
  ) async {
    _validateConfig(config);
    final uri = _buildUri(config, relativePath: relativePath);
    final response = await _send(
      method: 'PUT',
      uri: uri,
      config: config,
      extraHeaders: const {
        'Content-Type': 'application/octet-stream',
      },
      body: bytes,
    );

    final code = response.statusCode;
    if (code == 200 || code == 201 || code == 204) {
      return _cleanEtag(response.headers['etag']);
    }
    _throwForStatus(code, context: '上传加密文件');
  }

  @override
  Future<List<WebDavResource>> listDirectory(
    WebDavConfig config, {
    String? subPath,
  }) async {
    _validateConfig(config);
    final uri = _buildUri(
      config,
      relativePath: subPath,
      trailingSlash: true,
    );
    final response = await _send(
      method: 'PROPFIND',
      uri: uri,
      config: config,
      extraHeaders: const {
        'Depth': '1',
        'Content-Type': 'application/xml; charset=utf-8',
      },
      body: utf8.encode(_propfindBody),
    );

    final code = response.statusCode;
    if (code == 404) return const [];
    if (code == 207) {
      final cleanPrefix = subPath != null
          ? WebDavConfig.normalizeRemoteDir(subPath)
          : '';
      return parsePropfindXml(
        utf8.decode(response.bodyBytes, allowMalformed: true),
        requestPath: uri.path,
        includeSelf: false,
        relativePrefix: cleanPrefix,
      );
    }
    _throwForStatus(code, context: '列出远端目录');
  }

  @override
  Future<void> deleteFile(WebDavConfig config, String relativePath) async {
    _validateConfig(config);
    final uri = _buildUri(config, relativePath: relativePath);
    final response = await _send(
      method: 'DELETE',
      uri: uri,
      config: config,
    );

    final code = response.statusCode;
    if (code == 200 || code == 202 || code == 204 || code == 404) {
      return;
    }
    _throwForStatus(code, context: '删除远端文件');
  }

  /// 构造包含基础地址、同步目录与相对路径的完整 URI
  Uri _buildUri(
    WebDavConfig config, {
    bool includeRemoteDir = true,
    String? relativePath,
    bool trailingSlash = false,
  }) {
    final extra = <String>[
      if (includeRemoteDir) ..._splitSegments(config.normalizedRemoteDir),
      if (relativePath != null) ..._splitSegments(relativePath),
    ];
    return _buildUriFromExtraSegments(
      config,
      extra,
      trailingSlash: trailingSlash,
    );
  }

  Uri _buildUriFromExtraSegments(
    WebDavConfig config,
    List<String> extraSegments, {
    bool trailingSlash = false,
  }) {
    final base = Uri.parse(config.normalizedServerUrl);
    final baseSegments = base.pathSegments.where((s) => s.isNotEmpty).toList();
    final combined = [...baseSegments, ...extraSegments];
    if (trailingSlash) {
      combined.add('');
    }
    return base.replace(pathSegments: combined);
  }

  Future<http.Response> _send({
    required String method,
    required Uri uri,
    required WebDavConfig config,
    Map<String, String>? extraHeaders,
    List<int>? body,
    int redirectDepth = 0,
  }) async {
    try {
      final request = http.Request(method, uri);
      request.followRedirects = false;
      request.headers.addAll({
        'Authorization': _basicAuthHeader(config.username.trim(), config.password),
        'User-Agent': _userAgent,
        ...?extraHeaders,
      });
      if (body != null) {
        request.bodyBytes = body;
      }

      final streamed = await _client.send(request).timeout(requestTimeout);
      final response = await http.Response.fromStream(streamed);

      // 显式处理 301/302/307/308 重定向 (如缺少末尾斜杠或 HTTP->HTTPS 跳转)
      if (_isRedirect(response.statusCode) && redirectDepth < 2) {
        final location = response.headers['location'];
        if (location != null && location.isNotEmpty) {
          final nextUri = uri.resolve(location);
          // 防止重定向把凭据泄露到不同域名
          if (nextUri.host.toLowerCase() == uri.host.toLowerCase()) {
            return await _send(
              method: method,
              uri: nextUri,
              config: config,
              extraHeaders: extraHeaders,
              body: body,
              redirectDepth: redirectDepth + 1,
            );
          }
        }
      }

      return response;
    } on TimeoutException {
      throw const SyncNetworkException('连接 WebDAV 服务器超时，请检查网络或服务器地址');
    } on SyncException {
      rethrow;
    } catch (e) {
      if (kIsWeb) {
        throw const SyncNetworkException(
          '无法连接 WebDAV 服务器（浏览器端可能受跨域 CORS 策略限制，建议使用客户端或为 WebDAV 开启 CORS）',
        );
      }
      throw SyncNetworkException('网络请求失败，请检查服务器地址与网络连接（$e）');
    }
  }

  void _validateConfig(WebDavConfig config) {
    final urlError = WebDavConfig.validateServerUrl(config.serverUrl);
    if (urlError != null) {
      throw SyncConfigException(urlError);
    }
    if (config.username.trim().isEmpty || config.password.isEmpty) {
      throw const SyncConfigException('请完整填写 WebDAV 账号与密码');
    }
  }

  Never _throwForStatus(int code, {required String context}) {
    if (code == 401) {
      throw const SyncAuthException(
        '认证失败 (401)：请检查账号或密码（坚果云需使用应用专用密码）',
      );
    }
    if (code == 403) {
      throw const SyncAuthException(
        '权限不足 (403)：请检查 WebDAV 路径与读写权限',
      );
    }
    if (code == 404) {
      throw SyncServerException(
        '$context失败：路径不存在 (404)，请检查服务器地址与远端目录',
        statusCode: code,
      );
    }
    if (code == 405) {
      throw SyncServerException(
        '$context失败：目标地址不支持此 WebDAV 方法 (405)，请核对 WebDAV 入口地址',
        statusCode: code,
      );
    }
    if (code == 409) {
      throw SyncServerException(
        '$context失败：远端目录冲突或父目录不存在 (409)',
        statusCode: code,
      );
    }
    if (code == 429 || code == 503) {
      throw SyncServerException(
        'WebDAV 服务器限流或暂时繁忙 (HTTP $code)，请稍后重试',
        statusCode: code,
      );
    }
    if (code == 507) {
      throw const SyncServerException(
        '云端存储空间不足 (507)，请清理空间后重试',
        statusCode: 507,
      );
    }
    throw SyncServerException(
      '$context失败：服务器返回异常状态 (HTTP $code)',
      statusCode: code,
    );
  }

  static bool _isRedirect(int code) =>
      code == 301 || code == 302 || code == 307 || code == 308;

  static String _basicAuthHeader(String username, String password) {
    return 'Basic ${base64Encode(utf8.encode('$username:$password'))}';
  }

  static List<String> _splitSegments(String raw) {
    return raw
        .trim()
        .replaceAll('\\', '/')
        .split('/')
        .map((s) => s.trim())
        .where((s) => s.isNotEmpty)
        .toList();
  }

  static String _fileName(String path) {
    final segments = _splitSegments(path);
    return segments.isEmpty ? '' : segments.last;
  }

  static String _parentDir(String path) {
    final segments = _splitSegments(path);
    if (segments.length <= 1) return '';
    return segments.sublist(0, segments.length - 1).join('/');
  }

  static String? _cleanEtag(String? raw) {
    final clean = raw?.trim();
    if (clean == null || clean.isEmpty) return null;
    return clean;
  }

  /// 解析 RFC 4918 PROPFIND 207 Multi-Status XML 响应 (命名空间前缀无关)
  @visibleForTesting
  static List<WebDavResource> parsePropfindXml(
    String xmlText, {
    required String requestPath,
    required bool includeSelf,
    String relativePrefix = '',
  }) {
    final XmlDocument document;
    try {
      document = XmlDocument.parse(xmlText);
    } catch (_) {
      return const [];
    }

    final normalizedRequestPath = _normalizeDecodedPath(requestPath);
    final results = <WebDavResource>[];

    final responses = document.descendants.whereType<XmlElement>().where(
      (e) => e.name.local.toLowerCase() == 'response',
    );

    for (final responseEl in responses) {
      final hrefEl = _firstDirectOrDescendant(responseEl, 'href');
      final rawHref = hrefEl?.innerText.trim() ?? '';
      if (rawHref.isEmpty) continue;

      final hrefPath = _extractHrefPath(rawHref);
      final normalizedHrefPath = _normalizeDecodedPath(hrefPath);

      if (!includeSelf && normalizedHrefPath == normalizedRequestPath) {
        continue;
      }

      // 优先选择 HTTP 200 的 propstat，兜底取第一个 propstat
      final propstats = responseEl.childElements
          .where((e) => e.name.local.toLowerCase() == 'propstat')
          .toList();
      XmlElement? propEl;
      for (final ps in propstats) {
        final statusText = _firstDirectOrDescendant(ps, 'status')?.innerText ?? '';
        if (statusText.contains(' 200 ')) {
          propEl = _firstDirectOrDescendant(ps, 'prop');
          break;
        }
      }
      propEl ??= propstats.isNotEmpty
          ? _firstDirectOrDescendant(propstats.first, 'prop')
          : null;

      final resourceTypeEl = propEl != null
          ? _firstDirectOrDescendant(propEl, 'resourcetype')
          : null;
      final isDirectory = (resourceTypeEl?.childElements.any(
            (c) => c.name.local.toLowerCase() == 'collection',
          ) ??
          false) ||
          hrefPath.endsWith('/');

      final sizeText = propEl != null
          ? _firstDirectOrDescendant(propEl, 'getcontentlength')?.innerText.trim()
          : null;
      final lastModText = propEl != null
          ? _firstDirectOrDescendant(propEl, 'getlastmodified')?.innerText.trim()
          : null;
      final etagText = propEl != null
          ? _firstDirectOrDescendant(propEl, 'getetag')?.innerText.trim()
          : null;

      final segments = normalizedHrefPath
          .split('/')
          .where((s) => s.isNotEmpty)
          .toList();
      final name = segments.isNotEmpty ? segments.last : '';
      if (name.isEmpty) continue;

      final relPath = relativePrefix.isEmpty ? name : '$relativePrefix/$name';

      results.add(
        WebDavResource(
          name: name,
          relativePath: relPath,
          isDirectory: isDirectory,
          sizeBytes: int.tryParse(sizeText ?? '') ?? 0,
          lastModified: parseWebDavDate(lastModText),
          etag: _cleanEtag(etagText),
        ),
      );
    }

    return results;
  }

  static XmlElement? _firstDirectOrDescendant(XmlElement parent, String local) {
    final target = local.toLowerCase();
    for (final child in parent.childElements) {
      if (child.name.local.toLowerCase() == target) return child;
    }
    for (final node in parent.descendants.whereType<XmlElement>()) {
      if (node.name.local.toLowerCase() == target) return node;
    }
    return null;
  }

  static String _extractHrefPath(String rawHref) {
    final parsed = Uri.tryParse(rawHref);
    if (parsed != null && parsed.hasScheme) {
      return parsed.path;
    }
    return rawHref;
  }

  static String _normalizeDecodedPath(String rawPath) {
    var decoded = rawPath;
    try {
      decoded = Uri.decodeComponent(rawPath);
    } catch (_) {
      // 保留原值防止畸形百分号编码抛异常
    }
    final segments = decoded.split('/').where((s) => s.isNotEmpty).toList();
    return '/${segments.join('/')}';
  }

  /// 纯 Dart 解析 RFC 1123 HTTP 日期与 ISO-8601 日期 (兼容 Web 平台)
  @visibleForTesting
  static DateTime? parseWebDavDate(String? raw) {
    if (raw == null) return null;
    final clean = raw.trim();
    if (clean.isEmpty) return null;

    // 1. 先尝试 ISO-8601
    final iso = DateTime.tryParse(clean);
    if (iso != null) return iso.toUtc();

    // 2. 解析 RFC 1123: "Mon, 07 Dec 2026 06:00:00 GMT"
    final match = _rfc1123Regex.firstMatch(clean);
    if (match == null) return null;
    final day = int.tryParse(match.group(1)!);
    final month = _months[match.group(2)!.toLowerCase()];
    final year = int.tryParse(match.group(3)!);
    final hour = int.tryParse(match.group(4)!);
    final minute = int.tryParse(match.group(5)!);
    final second = int.tryParse(match.group(6)!);
    if (day == null ||
        month == null ||
        year == null ||
        hour == null ||
        minute == null ||
        second == null) {
      return null;
    }
    return DateTime.utc(year, month, day, hour, minute, second);
  }

  static final _rfc1123Regex = RegExp(
    r'^(?:[A-Za-z]{3},\s+)?(\d{1,2})\s+([A-Za-z]{3})\s+(\d{4})\s+(\d{2}):(\d{2}):(\d{2})\s+(?:GMT|UTC|\+0000)$',
    caseSensitive: false,
  );

  static const _months = <String, int>{
    'jan': 1,
    'feb': 2,
    'mar': 3,
    'apr': 4,
    'may': 5,
    'jun': 6,
    'jul': 7,
    'aug': 8,
    'sep': 9,
    'oct': 10,
    'nov': 11,
    'dec': 12,
  };
}
