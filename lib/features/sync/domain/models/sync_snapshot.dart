/// 云端加密备份快照条目元数据
class SyncSnapshot {
  final String fileName;

  /// 相对于远端同步根目录的路径 (如 backups/feathernote-20261207-140000.fnenc)
  final String remotePath;

  final int sizeBytes;
  final DateTime? lastModified;
  final String? etag;

  const SyncSnapshot({
    required this.fileName,
    required this.remotePath,
    required this.sizeBytes,
    this.lastModified,
    this.etag,
  });

  /// 人类可读的文件体积
  String get formattedSize => formatBytes(sizeBytes);

  static String formatBytes(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) {
      return '${(bytes / 1024).toStringAsFixed(1)} KB';
    }
    return '${(bytes / (1024 * 1024)).toStringAsFixed(2)} MB';
  }
}
