/// 上次成功同步时单条笔记的基线摘要
class SyncNoteBaseline {
  final String hash;
  final int updatedAtSeconds;

  const SyncNoteBaseline({
    required this.hash,
    required this.updatedAtSeconds,
  });

  Map<String, dynamic> toJson() => {
        'h': hash,
        'u': updatedAtSeconds,
      };

  factory SyncNoteBaseline.fromJson(Map<String, dynamic> json) {
    return SyncNoteBaseline(
      hash: (json['h'] as String?) ?? '',
      updatedAtSeconds: (json['u'] as num?)?.toInt() ?? 0,
    );
  }
}

/// 上次成功同步时单个标签的基线摘要
class SyncTagBaseline {
  final String? color;
  final String hash;

  const SyncTagBaseline({
    this.color,
    required this.hash,
  });

  Map<String, dynamic> toJson() => {
        'c': color,
        'h': hash,
      };

  factory SyncTagBaseline.fromJson(Map<String, dynamic> json) {
    return SyncTagBaseline(
      color: json['c'] as String?,
      hash: (json['h'] as String?) ?? '',
    );
  }
}

/// 本地最近一次成功同步的基线清单 (用于三向合并与永久删除传播)
class SyncManifest {
  /// 对应的 WebDAV 配置作用域指纹 (切换账号或目录时忽略旧基线)
  final String scopeKey;

  /// 上次成功同步的时间 (UTC)
  final DateTime lastSyncedAt;

  /// 上次同步时远端同步文件的 ETag (用于无变更快速跳过)
  final String? lastRemoteEtag;

  /// 上次同步完成时本地全量数据摘要
  final String localStateHash;

  /// 上次同步时的笔记基线 (noteId -> 摘要)
  final Map<String, SyncNoteBaseline> notes;

  /// 上次同步时的标签基线 (tagName -> 摘要)
  final Map<String, SyncTagBaseline> tags;

  const SyncManifest({
    required this.scopeKey,
    required this.lastSyncedAt,
    this.lastRemoteEtag,
    required this.localStateHash,
    required this.notes,
    required this.tags,
  });

  Map<String, dynamic> toJson() {
    return {
      'scopeKey': scopeKey,
      'lastSyncedAt': lastSyncedAt.toUtc().toIso8601String(),
      'lastRemoteEtag': lastRemoteEtag,
      'localStateHash': localStateHash,
      'notes': {
        for (final e in notes.entries) e.key: e.value.toJson(),
      },
      'tags': {
        for (final e in tags.entries) e.key: e.value.toJson(),
      },
    };
  }

  factory SyncManifest.fromJson(Map<String, dynamic> json) {
    final rawNotes = json['notes'] as Map<String, dynamic>? ?? const {};
    final rawTags = json['tags'] as Map<String, dynamic>? ?? const {};

    return SyncManifest(
      scopeKey: (json['scopeKey'] as String?) ?? '',
      lastSyncedAt:
          DateTime.tryParse((json['lastSyncedAt'] ?? '').toString())?.toUtc() ??
          DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
      lastRemoteEtag: json['lastRemoteEtag'] as String?,
      localStateHash: (json['localStateHash'] as String?) ?? '',
      notes: {
        for (final e in rawNotes.entries)
          e.key: SyncNoteBaseline.fromJson(
            Map<String, dynamic>.from(e.value as Map),
          ),
      },
      tags: {
        for (final e in rawTags.entries)
          e.key: SyncTagBaseline.fromJson(
            Map<String, dynamic>.from(e.value as Map),
          ),
      },
    );
  }
}
