import 'dart:typed_data';

import '../models/webdav_config.dart';

/// WebDAV 远端文件或目录元数据
class WebDavResource {
  final String name;
  final String relativePath;
  final bool isDirectory;
  final int sizeBytes;
  final DateTime? lastModified;
  final String? etag;

  const WebDavResource({
    required this.name,
    required this.relativePath,
    required this.isDirectory,
    this.sizeBytes = 0,
    this.lastModified,
    this.etag,
  });
}

/// WebDAV 下载得到的文件内容与元数据
class WebDavFileData {
  final Uint8List bytes;
  final String? etag;
  final DateTime? lastModified;

  const WebDavFileData({
    required this.bytes,
    this.etag,
    this.lastModified,
  });
}

/// 轻量 WebDAV 协议客户端抽象接口 (便于注入 Mock 实现进行单元测试)
abstract class WebDavClient {
  /// 验证服务器地址与账号密码可用性
  Future<void> testConnection(WebDavConfig config);

  /// 确保远端同步目录 (及可选子目录) 存在，不存在时逐级创建
  Future<void> ensureDirectory(WebDavConfig config, {String? subPath});

  /// 查询单个远端文件元信息；文件不存在时返回 null
  Future<WebDavResource?> statFile(WebDavConfig config, String relativePath);

  /// 下载远端文件；文件不存在时返回 null
  Future<WebDavFileData?> getFile(WebDavConfig config, String relativePath);

  /// 上传覆盖远端文件；返回服务端响应的 ETag (若支持)
  Future<String?> putFile(
    WebDavConfig config,
    String relativePath,
    Uint8List bytes,
  );

  /// 列出远端目录中的直接子项；目录不存在时返回空列表
  Future<List<WebDavResource>> listDirectory(
    WebDavConfig config, {
    String? subPath,
  });

  /// 删除远端文件 (不存在时视为幂等成功)
  Future<void> deleteFile(WebDavConfig config, String relativePath);
}
