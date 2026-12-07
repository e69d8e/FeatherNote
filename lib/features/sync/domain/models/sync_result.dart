import 'sync_payload.dart';

/// WebDAV 同步领域异常基类
class SyncException implements Exception {
  final String message;

  const SyncException(this.message);

  @override
  String toString() => message;
}

/// 配置缺失或非法
class SyncConfigException extends SyncException {
  const SyncConfigException(super.message);
}

/// 认证或权限失败 (HTTP 401 / 403)
class SyncAuthException extends SyncException {
  const SyncAuthException(super.message);
}

/// 网络不可达、超时或 CORS 受阻
class SyncNetworkException extends SyncException {
  const SyncNetworkException(super.message);
}

/// 加密口令错误或密文被篡改 (AEAD MAC 校验失败)
class SyncCryptoException extends SyncException {
  const SyncCryptoException(super.message);
}

/// 远端文件格式无法识别或版本不兼容
class SyncFormatException extends SyncException {
  const SyncFormatException(super.message);
}

/// WebDAV 服务端返回异常状态码
class SyncServerException extends SyncException {
  final int? statusCode;

  const SyncServerException(super.message, {this.statusCode});
}

/// 测试 WebDAV 连接返回的远端状态摘要
class WebDavConnectionStatus {
  final bool hasRemoteSyncFile;
  final int? remoteSyncFileSize;
  final DateTime? remoteSyncLastModified;
  final int snapshotCount;

  const WebDavConnectionStatus({
    required this.hasRemoteSyncFile,
    this.remoteSyncFileSize,
    this.remoteSyncLastModified,
    this.snapshotCount = 0,
  });
}

/// 一次同步操作的结果汇总
class SyncSummary {
  final DateTime syncedAt;
  final int uploadedCount;
  final int downloadedCount;
  final int deletedLocallyCount;
  final int deletedRemotelyCount;
  final int conflictCopiesCreated;
  final int totalNotes;
  final int totalTags;
  final bool alreadyUpToDate;
  final bool initializedRemote;

  const SyncSummary({
    required this.syncedAt,
    this.uploadedCount = 0,
    this.downloadedCount = 0,
    this.deletedLocallyCount = 0,
    this.deletedRemotelyCount = 0,
    this.conflictCopiesCreated = 0,
    required this.totalNotes,
    required this.totalTags,
    this.alreadyUpToDate = false,
    this.initializedRemote = false,
  });

  /// 面向用户的精简中文结果说明
  String get summaryMessage {
    if (initializedRemote) {
      return '首次同步完成：已加密上传 $totalNotes 条笔记、$totalTags 个标签';
    }
    if (alreadyUpToDate) {
      return '本地与云端已是最新，无需传输';
    }
    final parts = <String>[];
    if (downloadedCount > 0) parts.add('拉取 $downloadedCount 条');
    if (uploadedCount > 0) parts.add('上传 $uploadedCount 条');
    if (deletedLocallyCount > 0) parts.add('本地清理 $deletedLocallyCount 条');
    if (deletedRemotelyCount > 0) parts.add('云端清理 $deletedRemotelyCount 条');
    if (conflictCopiesCreated > 0) parts.add('保留 $conflictCopiesCreated 条冲突副本');
    if (parts.isEmpty) {
      return '同步完成（共 $totalNotes 条笔记、$totalTags 个标签）';
    }
    return '同步完成：${parts.join('，')}';
  }
}

/// 从云端解密出的恢复预览数据 (供用户在覆盖本机前确认数量)
class RestorePreview {
  final SyncPayload payload;
  final String? remoteEtag;
  final String sourceLabel;

  const RestorePreview({
    required this.payload,
    this.remoteEtag,
    required this.sourceLabel,
  });

  int get noteCount => payload.notes.length;
  int get tagCount => payload.tags.length;
  DateTime get syncedAt => payload.syncedAt;
}

/// 云端数据恢复模式
enum RestoreMode {
  /// 用云端数据完整覆盖本机 (适合全新换机，自动替换默认欢迎示例笔记)
  replaceLocal,

  /// 与本机现有数据智能合并 (保留两边独有笔记，不丢失本机新内容)
  mergeWithLocal,
}
