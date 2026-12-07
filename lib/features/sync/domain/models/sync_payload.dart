import '../../../notes/domain/models/note.dart';
import '../../../tags/domain/models/tag.dart';

/// 端到端加密前的同步/快照明文载荷
///
/// 包含全部笔记（活跃、归档、废纸篓）、标签配置以及永久删除墓碑，
/// 保证换机恢复和多端双向同步时完整还原所有状态。
class SyncPayload {
  static const formatId = 'feathernote-sync-payload';
  static const currentVersion = 1;

  final int version;
  final String deviceId;
  final DateTime syncedAt;
  final List<Note> notes;
  final List<Tag> tags;

  /// 已永久删除的笔记墓碑 (noteId -> 删除时间 UTC)
  final Map<String, DateTime> deletedNotes;

  /// 已永久删除的标签墓碑 (tagName -> 删除时间 UTC)
  final Map<String, DateTime> deletedTags;

  const SyncPayload({
    this.version = currentVersion,
    required this.deviceId,
    required this.syncedAt,
    required this.notes,
    required this.tags,
    this.deletedNotes = const {},
    this.deletedTags = const {},
  });

  Map<String, dynamic> toJson() {
    // 按稳定键排序，保证语义相同时序列化结果一致
    final sortedNotes = [...notes]..sort((a, b) => a.id.compareTo(b.id));
    final sortedTags = [...tags]..sort((a, b) => a.name.compareTo(b.name));
    final sortedDeletedNotes = deletedNotes.keys.toList()..sort();
    final sortedDeletedTags = deletedTags.keys.toList()..sort();

    return {
      'format': formatId,
      'version': version,
      'deviceId': deviceId,
      'syncedAt': syncedAt.toUtc().toIso8601String(),
      'notes': sortedNotes.map(_noteToUtcJson).toList(),
      'tags': sortedTags
          .map(
            (t) => {
              'id': t.id,
              'name': t.name,
              'color': t.color,
              'createdAt': t.createdAt.toUtc().toIso8601String(),
            },
          )
          .toList(),
      'deletedNotes': {
        for (final id in sortedDeletedNotes)
          id: deletedNotes[id]!.toUtc().toIso8601String(),
      },
      'deletedTags': {
        for (final name in sortedDeletedTags)
          name: deletedTags[name]!.toUtc().toIso8601String(),
      },
    };
  }

  static Map<String, dynamic> _noteToUtcJson(Note note) {
    return {
      'id': note.id,
      'title': note.title,
      'content': note.content,
      'colorId': note.colorId,
      'isPinned': note.isPinned,
      'isArchived': note.isArchived,
      'isDeleted': note.isDeleted,
      'tags': note.tags,
      'createdAt': note.createdAt.toUtc().toIso8601String(),
      'updatedAt': note.updatedAt.toUtc().toIso8601String(),
      'deletedAt': note.deletedAt?.toUtc().toIso8601String(),
    };
  }

  factory SyncPayload.fromJson(Map<String, dynamic> json) {
    final format = json['format'] as String?;
    if (format != null &&
        format != formatId &&
        format != 'feathernote-backup') {
      throw FormatException('不支持的同步载荷格式：$format');
    }

    final rawNotes = json['notes'] as List<dynamic>? ?? const [];
    final rawTags = json['tags'] as List<dynamic>? ?? const [];
    final rawDeletedNotes =
        json['deletedNotes'] as Map<String, dynamic>? ?? const {};
    final rawDeletedTags =
        json['deletedTags'] as Map<String, dynamic>? ?? const {};

    final notes = rawNotes
        .map((e) => Note.fromJson(Map<String, dynamic>.from(e as Map)))
        .toList();

    final tags = rawTags
        .map((e) {
          final map = Map<String, dynamic>.from(e as Map);
          final name = (map['name'] ?? '').toString().trim();
          if (name.isEmpty) return null;
          return Tag(
            id: (map['id'] ?? name).toString(),
            name: name,
            color: map['color'] as String?,
            createdAt:
                DateTime.tryParse((map['createdAt'] ?? '').toString()) ??
                DateTime.now().toUtc(),
          );
        })
        .whereType<Tag>()
        .toList();

    final deletedNotes = <String, DateTime>{};
    for (final entry in rawDeletedNotes.entries) {
      final parsed = DateTime.tryParse(entry.value.toString());
      if (parsed != null) {
        deletedNotes[entry.key] = parsed.toUtc();
      }
    }

    final deletedTags = <String, DateTime>{};
    for (final entry in rawDeletedTags.entries) {
      final parsed = DateTime.tryParse(entry.value.toString());
      if (parsed != null) {
        deletedTags[entry.key] = parsed.toUtc();
      }
    }

    final syncedAtRaw =
        (json['syncedAt'] ?? json['exportedAt'] ?? '').toString();

    return SyncPayload(
      version: (json['version'] as num?)?.toInt() ?? currentVersion,
      deviceId: (json['deviceId'] as String?) ?? '',
      syncedAt: DateTime.tryParse(syncedAtRaw)?.toUtc() ?? DateTime.now().toUtc(),
      notes: notes,
      tags: tags,
      deletedNotes: deletedNotes,
      deletedTags: deletedTags,
    );
  }
}
