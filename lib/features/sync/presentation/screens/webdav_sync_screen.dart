import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/providers/database_provider.dart';
import '../../../../core/utils/app_feedback.dart';
import '../../../../core/utils/date_formatter.dart';
import '../../../../core/widgets/feather_content_width.dart';
import '../../domain/models/sync_result.dart';
import '../../domain/models/sync_snapshot.dart';
import '../../domain/models/webdav_config.dart';
import '../controllers/sync_controller.dart';
import '../widgets/passphrase_prompt_dialog.dart';

/// WebDAV 端到端加密同步与云端快照管理页面
class WebDavSyncScreen extends ConsumerStatefulWidget {
  const WebDavSyncScreen({super.key});

  @override
  ConsumerState<WebDavSyncScreen> createState() => _WebDavSyncScreenState();
}

class _WebDavSyncScreenState extends ConsumerState<WebDavSyncScreen> {
  final _serverUrlCtrl = TextEditingController();
  final _usernameCtrl = TextEditingController();
  final _passwordCtrl = TextEditingController();
  final _remoteDirCtrl = TextEditingController();
  final _passphraseCtrl = TextEditingController();

  WebDavPreset _preset = WebDavPreset.jianguoyun;
  bool _rememberPassphrase = true;
  bool _autoSyncOnStartup = false;
  int _maxSnapshots = WebDavConfig.defaultMaxSnapshots;

  bool _obscurePassword = true;
  bool _obscurePassphrase = true;
  bool _formHydrated = false;
  bool _dirty = false;

  @override
  void initState() {
    super.initState();
    final syncState = ref.read(syncControllerProvider);
    if (syncState.initialized) {
      _hydrateForm(syncState.config);
      _maybeLoadSnapshotsOnOpen(syncState);
    }
  }

  @override
  void dispose() {
    _serverUrlCtrl.dispose();
    _usernameCtrl.dispose();
    _passwordCtrl.dispose();
    _remoteDirCtrl.dispose();
    _passphraseCtrl.dispose();
    super.dispose();
  }

  void _hydrateForm(WebDavConfig config) {
    _formHydrated = true;
    _serverUrlCtrl.text = config.serverUrl;
    _usernameCtrl.text = config.username;
    _passwordCtrl.text = config.password;
    _remoteDirCtrl.text = config.remoteDir;
    _passphraseCtrl.text = config.passphrase;
    _rememberPassphrase = config.rememberPassphrase;
    _autoSyncOnStartup = config.autoSyncOnStartup;
    _maxSnapshots = config.maxBackupSnapshots;
    _preset = config.serverUrl.isEmpty
        ? WebDavPreset.jianguoyun
        : WebDavPreset.detectFromUrl(config.serverUrl);
    _dirty = false;
  }

  void _maybeLoadSnapshotsOnOpen(SyncState syncState) {
    if (!syncState.config.isServerConfigured ||
        syncState.snapshotsLoaded ||
        syncState.isBusy) {
      return;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      ref
          .read(syncControllerProvider.notifier)
          .refreshSnapshots()
          .catchError((_) => const <SyncSnapshot>[]);
    });
  }

  WebDavConfig _buildDraftConfig() {
    return WebDavConfig(
      serverUrl: _serverUrlCtrl.text.trim(),
      username: _usernameCtrl.text.trim(),
      password: _passwordCtrl.text,
      remoteDir: _remoteDirCtrl.text.trim(),
      passphrase: _rememberPassphrase ? _passphraseCtrl.text : '',
      rememberPassphrase: _rememberPassphrase,
      autoSyncOnStartup: _rememberPassphrase ? _autoSyncOnStartup : false,
      maxBackupSnapshots: _maxSnapshots,
    );
  }

  void _markDirty() {
    if (!_dirty) {
      setState(() => _dirty = true);
    }
  }

  void _selectPreset(WebDavPreset preset) {
    setState(() {
      _preset = preset;
      final currentUrl = _serverUrlCtrl.text.trim();
      final isDefaultFromOtherPreset = WebDavPreset.values.any(
        (p) => p.defaultUrl.isNotEmpty && p.defaultUrl == currentUrl,
      );
      if (preset.defaultUrl.isNotEmpty &&
          (currentUrl.isEmpty || isDefaultFromOtherPreset)) {
        _serverUrlCtrl.text = preset.defaultUrl;
      }
      _dirty = true;
    });
  }

  String? _validateServerFields(WebDavConfig config) {
    final urlErr = WebDavConfig.validateServerUrl(config.serverUrl);
    if (urlErr != null) return urlErr;
    if (config.username.trim().isEmpty) return '请输入 WebDAV 账号';
    if (config.password.isEmpty) return '请输入 WebDAV 密码或应用密码';
    return null;
  }

  /// 获取本次操作使用的加密口令：优先使用输入框/已保存口令，未记住时弹窗临时输入
  Future<String?> _obtainPassphrase(
    WebDavConfig config, {
    required String actionLabel,
  }) async {
    final typed = _passphraseCtrl.text;
    if (typed.isNotEmpty) return typed;
    if (config.passphrase.isNotEmpty) return config.passphrase;
    if (!mounted) return null;
    return showPassphrasePromptDialog(
      context,
      title: '输入加密口令以$actionLabel',
      confirmLabel: actionLabel,
    );
  }

  /// 执行网络操作前校验并按需自动保存表单配置
  Future<WebDavConfig?> _prepareConfig({bool saveIfDirty = true}) async {
    final draft = _buildDraftConfig();
    final err = _validateServerFields(draft);
    if (err != null) {
      showAppSnackBar(context, err, isError: true);
      return null;
    }
    if (saveIfDirty && _dirty) {
      await ref.read(syncControllerProvider.notifier).saveConfig(draft);
      if (mounted) {
        setState(() => _dirty = false);
      }
    }
    return draft;
  }

  Future<void> _handleSaveConfig() async {
    final draft = _buildDraftConfig();
    final err = _validateServerFields(draft);
    if (err != null) {
      showAppSnackBar(context, err, isError: true);
      return;
    }
    if (draft.rememberPassphrase && draft.passphrase.isEmpty) {
      showAppSnackBar(
        context,
        '请设置端到端加密口令（或关闭「记住加密口令」以在每次同步时输入）',
        isError: true,
      );
      return;
    }

    await ref.read(syncControllerProvider.notifier).saveConfig(draft);
    if (!mounted) return;
    setState(() => _dirty = false);
    showAppSnackBar(context, 'WebDAV 配置已保存');
  }

  Future<void> _handleTestConnection() async {
    final draft = _buildDraftConfig();
    final err = _validateServerFields(draft);
    if (err != null) {
      showAppSnackBar(context, err, isError: true);
      return;
    }

    try {
      final status =
          await ref.read(syncControllerProvider.notifier).testConnection(draft);
      if (!mounted) return;
      final hint = status.hasRemoteSyncFile
          ? '连接成功！云端已发现加密同步数据（${status.snapshotCount} 份历史快照）'
          : '连接成功！云端尚无同步数据，点击「立即同步」即可首次上传';
      showAppSnackBar(context, hint);
    } catch (e) {
      if (!mounted) return;
      showAppSnackBar(context, '$e', isError: true);
    }
  }

  Future<void> _handleSyncNow({bool overwriteRemote = false}) async {
    final config = await _prepareConfig();
    if (config == null || !mounted) return;

    final passphrase = await _obtainPassphrase(
      config,
      actionLabel: overwriteRemote ? '覆盖云端' : '双向同步',
    );
    if (passphrase == null || passphrase.isEmpty || !mounted) return;

    try {
      final summary = await ref.read(syncControllerProvider.notifier).syncNow(
            configOverride: config,
            passphraseOverride: passphrase,
            overwriteRemote: overwriteRemote,
          );
      if (!mounted) return;
      showAppSnackBar(
        context,
        overwriteRemote
            ? '已用本机数据重新加密覆盖云端（${summary.totalNotes} 条笔记）'
            : summary.summaryMessage,
      );
    } catch (e) {
      if (!mounted) return;
      showAppSnackBar(context, '$e', isError: true);
    }
  }

  Future<void> _handleCreateSnapshot() async {
    final config = await _prepareConfig();
    if (config == null || !mounted) return;

    final passphrase = await _obtainPassphrase(
      config,
      actionLabel: '创建快照',
    );
    if (passphrase == null || passphrase.isEmpty || !mounted) return;

    try {
      final created = await ref
          .read(syncControllerProvider.notifier)
          .createBackupSnapshot(
            configOverride: config,
            passphraseOverride: passphrase,
          );
      if (!mounted) return;
      showAppSnackBar(
        context,
        '加密快照已上传：${created.fileName} (${created.formattedSize})',
      );
    } catch (e) {
      if (!mounted) return;
      showAppSnackBar(context, '$e', isError: true);
    }
  }

  Future<void> _handleRestoreFromSyncFile() async {
    final config = await _prepareConfig();
    if (config == null || !mounted) return;

    final passphrase = await _obtainPassphrase(
      config,
      actionLabel: '解密并恢复',
    );
    if (passphrase == null || passphrase.isEmpty || !mounted) return;

    try {
      final preview = await ref
          .read(syncControllerProvider.notifier)
          .previewRestoreFromSyncFile(
            configOverride: config,
            passphraseOverride: passphrase,
          );
      if (!mounted) return;
      await _showRestoreConfirmDialog(config, preview);
    } catch (e) {
      if (!mounted) return;
      showAppSnackBar(context, '$e', isError: true);
    }
  }

  Future<void> _handleRestoreFromSnapshot(SyncSnapshot snapshot) async {
    final config = await _prepareConfig();
    if (config == null || !mounted) return;

    final passphrase = await _obtainPassphrase(
      config,
      actionLabel: '解密快照',
    );
    if (passphrase == null || passphrase.isEmpty || !mounted) return;

    try {
      final preview = await ref
          .read(syncControllerProvider.notifier)
          .previewRestoreFromSnapshot(
            snapshot,
            configOverride: config,
            passphraseOverride: passphrase,
          );
      if (!mounted) return;
      await _showRestoreConfirmDialog(config, preview);
    } catch (e) {
      if (!mounted) return;
      showAppSnackBar(context, '$e', isError: true);
    }
  }

  Future<void> _showRestoreConfirmDialog(
    WebDavConfig config,
    RestorePreview preview,
  ) async {
    final localNotes = await ref.read(noteRepositoryProvider).getAllNotes();
    if (!mounted) return;

    var selectedMode = RestoreMode.replaceLocal;

    final chosenMode = await showDialog<RestoreMode>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) {
          final colorScheme = Theme.of(ctx).colorScheme;
          return AlertDialog(
            title: const Row(
              children: [
                Icon(Icons.cloud_download_outlined, size: 22),
                SizedBox(width: 8),
                Text('确认从云端恢复'),
              ],
            ),
            content: SizedBox(
              width: 420,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: colorScheme.surfaceContainer,
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          preview.sourceLabel,
                          style: const TextStyle(fontWeight: FontWeight.w600),
                        ),
                        const SizedBox(height: 4),
                        Text(
                          '云端数据：${preview.noteCount} 条笔记 · ${preview.tagCount} 个标签',
                          style: Theme.of(ctx).textTheme.bodyMedium,
                        ),
                        Text(
                          '生成时间：${DateFormatter.formatFull(preview.syncedAt.toLocal())}',
                          style: Theme.of(ctx).textTheme.bodySmall?.copyWith(
                                color: colorScheme.onSurfaceVariant,
                              ),
                        ),
                        const SizedBox(height: 4),
                        Text(
                          '当前本机：共 ${localNotes.length} 条笔记',
                          style: Theme.of(ctx).textTheme.bodySmall?.copyWith(
                                color: colorScheme.onSurfaceVariant,
                              ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 12),
                  _buildRestoreModeOption(
                    ctx,
                    mode: RestoreMode.replaceLocal,
                    groupValue: selectedMode,
                    title: '覆盖本机数据（推荐全新换机）',
                    subtitle: '以云端数据完整替换本机全部笔记与标签，避免残留默认欢迎示例笔记',
                    onTap: () => setDialogState(
                      () => selectedMode = RestoreMode.replaceLocal,
                    ),
                  ),
                  const SizedBox(height: 6),
                  _buildRestoreModeOption(
                    ctx,
                    mode: RestoreMode.mergeWithLocal,
                    groupValue: selectedMode,
                    title: '与本机数据合并',
                    subtitle: '保留本机现有笔记并导入云端内容，同 ID 内容不同时自动保留冲突副本',
                    onTap: () => setDialogState(
                      () => selectedMode = RestoreMode.mergeWithLocal,
                    ),
                  ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: const Text('取消'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(ctx, selectedMode),
                child: Text(
                  selectedMode == RestoreMode.replaceLocal
                      ? '确认覆盖恢复'
                      : '确认合并恢复',
                ),
              ),
            ],
          );
        },
      ),
    );

    if (chosenMode == null || !mounted) return;

    try {
      final summary = await ref
          .read(syncControllerProvider.notifier)
          .applyRestore(preview, chosenMode, configOverride: config);
      if (!mounted) return;
      final msg = chosenMode == RestoreMode.replaceLocal
          ? '换机恢复完成：已还原 ${summary.totalNotes} 条笔记、${summary.totalTags} 个标签'
          : '合并恢复完成：共 ${summary.totalNotes} 条笔记'
              '${summary.conflictCopiesCreated > 0 ? '（保留 ${summary.conflictCopiesCreated} 条冲突副本）' : ''}';
      showAppSnackBar(context, msg);
    } catch (e) {
      if (!mounted) return;
      showAppSnackBar(context, '恢复失败：$e', isError: true);
    }
  }

  Widget _buildRestoreModeOption(
    BuildContext context, {
    required RestoreMode mode,
    required RestoreMode groupValue,
    required String title,
    required String subtitle,
    required VoidCallback onTap,
  }) {
    final selected = mode == groupValue;
    final colorScheme = Theme.of(context).colorScheme;
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(12),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(12),
          border: Border.all(
            color: selected
                ? colorScheme.primary
                : colorScheme.outline.withValues(alpha: 0.25),
            width: selected ? 1.5 : 1,
          ),
          color: selected
              ? colorScheme.primaryContainer.withValues(alpha: 0.25)
              : null,
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.only(top: 2),
              child: Icon(
                selected
                    ? Icons.radio_button_checked_rounded
                    : Icons.radio_button_off_rounded,
                size: 20,
                color: selected
                    ? colorScheme.primary
                    : colorScheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    style: const TextStyle(
                      fontWeight: FontWeight.w600,
                      fontSize: 14,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    subtitle,
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          color: colorScheme.onSurfaceVariant,
                        ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _handleDeleteSnapshot(SyncSnapshot snapshot) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('删除云端快照？'),
        content: Text('确定删除「${snapshot.fileName}」吗？此操作仅删除该历史快照，不影响本机笔记。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(ctx).colorScheme.error,
              foregroundColor: Theme.of(ctx).colorScheme.onError,
            ),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;

    final config = await _prepareConfig(saveIfDirty: false);
    if (config == null || !mounted) return;
    try {
      await ref
          .read(syncControllerProvider.notifier)
          .deleteSnapshot(snapshot, configOverride: config);
      if (!mounted) return;
      showAppSnackBar(context, '已删除快照 ${snapshot.fileName}');
    } catch (e) {
      if (!mounted) return;
      showAppSnackBar(context, '$e', isError: true);
    }
  }

  Future<void> _handleRefreshSnapshots() async {
    final config = await _prepareConfig(saveIfDirty: false);
    if (config == null || !mounted) return;
    try {
      await ref
          .read(syncControllerProvider.notifier)
          .refreshSnapshots(configOverride: config);
    } catch (e) {
      if (!mounted) return;
      showAppSnackBar(context, '$e', isError: true);
    }
  }

  Future<void> _handleOverwriteRemoteMenu() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('用本机数据覆盖云端？'),
        content: const Text(
          '此操作将跳过下载合并，直接使用当前本机数据与当前加密口令覆盖云端同步文件。\n\n'
          '适合在更换加密口令或确定以本机为准时使用。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('确认覆盖云端'),
          ),
        ],
      ),
    );
    if (confirmed == true && mounted) {
      await _handleSyncNow(overwriteRemote: true);
    }
  }

  Future<void> _handleClearConfigMenu() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('清除 WebDAV 配置？'),
        content: const Text('将移除本机保存的服务器地址、账号密码、加密口令与同步基线，不会删除本机或云端的笔记。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(ctx).colorScheme.error,
              foregroundColor: Theme.of(ctx).colorScheme.onError,
            ),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('清除'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;

    await ref.read(syncControllerProvider.notifier).clearConfig();
    if (!mounted) return;
    setState(() {
      _hydrateForm(const WebDavConfig());
    });
    showAppSnackBar(context, '已清除本机 WebDAV 配置');
  }

  Future<void> _showMaxSnapshotsDialog() async {
    const options = [5, 10, 20, 30];
    final selected = await showDialog<int>(
      context: context,
      builder: (ctx) => SimpleDialog(
        title: const Text('云端快照保留数量'),
        children: options.map((count) {
          final isSelected = count == _maxSnapshots;
          return ListTile(
            leading: Icon(
              isSelected ? Icons.radio_button_checked : Icons.radio_button_off,
              color: isSelected ? Theme.of(ctx).colorScheme.primary : null,
            ),
            title: Text('最多保留 $count 份'),
            subtitle: const Text('超出后自动清理最早的加密快照'),
            onTap: () => Navigator.pop(ctx, count),
          );
        }).toList(),
      ),
    );
    if (selected != null && mounted) {
      setState(() {
        _maxSnapshots = selected;
        _dirty = true;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final syncState = ref.watch(syncControllerProvider);

    // 异步配置加载完成后仅回填一次，不覆盖用户正在输入的内容
    ref.listen<SyncState>(syncControllerProvider, (prev, next) {
      if (!_formHydrated && next.initialized) {
        setState(() => _hydrateForm(next.config));
        _maybeLoadSnapshotsOnOpen(next);
      }
    });

    final busy = syncState.isBusy;
    final hasServerFields = _serverUrlCtrl.text.trim().isNotEmpty &&
        _usernameCtrl.text.trim().isNotEmpty &&
        _passwordCtrl.text.isNotEmpty;

    return Scaffold(
      appBar: AppBar(
        title: const Text(
          'WebDAV 加密同步与备份',
          style: TextStyle(fontWeight: FontWeight.w600),
        ),
        actions: [
          if (syncState.config.isServerConfigured || hasServerFields)
            PopupMenuButton<String>(
              tooltip: '更多同步操作',
              enabled: !busy,
              onSelected: (action) async {
                switch (action) {
                  case 'overwrite_remote':
                    await _handleOverwriteRemoteMenu();
                    break;
                  case 'reset_baseline':
                    await ref
                        .read(syncControllerProvider.notifier)
                        .resetBaseline();
                    if (context.mounted) {
                      showAppSnackBar(context, '已重置同步基线');
                    }
                    break;
                  case 'clear_config':
                    await _handleClearConfigMenu();
                    break;
                }
              },
              itemBuilder: (ctx) => const [
                PopupMenuItem(
                  value: 'overwrite_remote',
                  child: ListTile(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    leading: Icon(Icons.cloud_upload_outlined, size: 20),
                    title: Text('用本机覆盖云端'),
                    subtitle: Text('更换加密口令后可用此重建云端'),
                  ),
                ),
                PopupMenuItem(
                  value: 'reset_baseline',
                  child: ListTile(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    leading: Icon(Icons.restart_alt_rounded, size: 20),
                    title: Text('重置同步基线'),
                    subtitle: Text('下次同步改为全量双向合并'),
                  ),
                ),
                PopupMenuDivider(),
                PopupMenuItem(
                  value: 'clear_config',
                  child: ListTile(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    leading: Icon(Icons.delete_outline_rounded, size: 20),
                    title: Text('清除 WebDAV 配置'),
                  ),
                ),
              ],
            ),
        ],
      ),
      body: FeatherContentWidth(
        maxWidth: 760,
        child: ListView(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 32),
          children: [
            _buildStatusCard(context, syncState, hasServerFields),
            if (kIsWeb) ...[
              const SizedBox(height: 12),
              _buildWebCorsNotice(context),
            ],
            const SizedBox(height: 20),
            _buildSectionTitle(context, 'WebDAV 连接与端到端加密'),
            const SizedBox(height: 8),
            _buildConfigCard(context, busy),
            const SizedBox(height: 20),
            _buildSnapshotsSection(context, syncState, hasServerFields),
          ],
        ),
      ),
    );
  }

  Widget _buildStatusCard(
    BuildContext context,
    SyncState syncState,
    bool hasServerFields,
  ) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final busy = syncState.isBusy;
    final hasError = syncState.lastError != null;
    final conn = syncState.connectionStatus;

    final String title;
    final String subtitle;
    final IconData leadingIcon;
    final Color iconColor;

    if (busy) {
      title = switch (syncState.activity) {
        SyncActivity.testing => '正在测试 WebDAV 连接…',
        SyncActivity.syncing => '正在执行端到端加密同步…',
        SyncActivity.backingUp => '正在加密并上传备份快照…',
        SyncActivity.loadingSnapshots => '正在刷新云端快照列表…',
        SyncActivity.restoring => '正在下载并解密云端数据…',
        SyncActivity.idle => '处理中…',
      };
      subtitle = '所有加解密均在本地完成，云端仅保存密文';
      leadingIcon = Icons.sync_rounded;
      iconColor = colorScheme.primary;
    } else if (hasError) {
      title = '同步遇到问题';
      subtitle = syncState.lastError!;
      leadingIcon = Icons.error_outline_rounded;
      iconColor = colorScheme.error;
    } else if (syncState.lastSyncedAt != null) {
      title = '端到端加密同步已就绪';
      final relTime = DateFormatter.formatRelative(syncState.lastSyncedAt!);
      subtitle = syncState.lastMessage != null
          ? '上次同步：$relTime · ${syncState.lastMessage}'
          : '上次同步：$relTime';
      leadingIcon = Icons.verified_user_outlined;
      iconColor = colorScheme.primary;
    } else if (syncState.config.isConfigured || hasServerFields) {
      title = '配置已就绪，等待首次同步';
      subtitle = syncState.lastMessage ?? '点击下方「立即同步」双向合并，或「换机恢复」直接还原云端笔记';
      leadingIcon = Icons.cloud_queue_rounded;
      iconColor = colorScheme.primary;
    } else {
      title = '尚未配置 WebDAV 云同步';
      subtitle = '支持坚果云、Nextcloud、NAS 等标准 WebDAV，AES-256-GCM 端到端加密，换机无忧';
      leadingIcon = Icons.shield_outlined;
      iconColor = colorScheme.onSurfaceVariant;
    }

    return Card(
      color: hasError
          ? colorScheme.errorContainer.withValues(alpha: 0.35)
          : null,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Container(
                  width: 40,
                  height: 40,
                  decoration: BoxDecoration(
                    color: iconColor.withValues(alpha: 0.12),
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: busy
                      ? Padding(
                          padding: const EdgeInsets.all(10),
                          child: CircularProgressIndicator(
                            strokeWidth: 2.2,
                            color: iconColor,
                          ),
                        )
                      : Icon(leadingIcon, color: iconColor, size: 22),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        title,
                        style: theme.textTheme.titleMedium?.copyWith(
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        subtitle,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: hasError
                              ? colorScheme.error
                              : colorScheme.onSurfaceVariant,
                          height: 1.45,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
            if (conn != null) ...[
              const SizedBox(height: 12),
              Container(
                width: double.infinity,
                padding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                decoration: BoxDecoration(
                  color: colorScheme.primaryContainer.withValues(alpha: 0.35),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Row(
                  children: [
                    Icon(
                      conn.hasRemoteSyncFile
                          ? Icons.cloud_done_outlined
                          : Icons.cloud_outlined,
                      size: 16,
                      color: colorScheme.primary,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        conn.hasRemoteSyncFile
                            ? '云端已发现同步数据'
                                '${conn.remoteSyncFileSize != null ? ' (${SyncSnapshot.formatBytes(conn.remoteSyncFileSize!)})' : ''}'
                                '${conn.remoteSyncLastModified != null ? ' · 更新于 ${DateFormatter.formatRelative(conn.remoteSyncLastModified!.toLocal())}' : ''}'
                                ' · ${conn.snapshotCount} 份快照'
                            : '云端目录已连通，暂无历史同步文件',
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: colorScheme.onSurface,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ],
            const SizedBox(height: 14),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                FilledButton.icon(
                  onPressed:
                      busy || !hasServerFields ? null : () => _handleSyncNow(),
                  icon: const Icon(Icons.sync_rounded, size: 18),
                  label: const Text('立即同步'),
                ),
                FilledButton.tonalIcon(
                  onPressed: busy || !hasServerFields
                      ? null
                      : _handleCreateSnapshot,
                  icon: const Icon(Icons.backup_outlined, size: 18),
                  label: const Text('创建加密快照'),
                ),
                OutlinedButton.icon(
                  onPressed: busy || !hasServerFields
                      ? null
                      : _handleRestoreFromSyncFile,
                  icon: const Icon(Icons.phonelink_setup_rounded, size: 18),
                  label: const Text('换机恢复'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildWebCorsNotice(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: colorScheme.secondaryContainer.withValues(alpha: 0.45),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(Icons.info_outline_rounded, size: 18, color: colorScheme.primary),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              '浏览器端直连 WebDAV 需服务端开启跨域 (CORS) 响应头；Android / macOS / Windows 客户端无此限制。',
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildConfigCard(BuildContext context, bool busy) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '快捷预设',
              style: theme.textTheme.labelMedium?.copyWith(
                color: colorScheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: WebDavPreset.values.map((preset) {
                return ChoiceChip(
                  label: Text(preset.label),
                  selected: _preset == preset,
                  onSelected: busy ? null : (_) => _selectPreset(preset),
                );
              }).toList(),
            ),
            const SizedBox(height: 16),

            // 服务器地址
            TextField(
              controller: _serverUrlCtrl,
              enabled: !busy,
              keyboardType: TextInputType.url,
              autocorrect: false,
              onChanged: (_) => setState(() => _dirty = true),
              decoration: InputDecoration(
                labelText: 'WebDAV 服务器地址',
                hintText: _preset.urlHint,
                prefixIcon: const Icon(Icons.dns_outlined, size: 20),
              ),
            ),
            const SizedBox(height: 12),

            // 账号
            TextField(
              controller: _usernameCtrl,
              enabled: !busy,
              keyboardType: TextInputType.emailAddress,
              autocorrect: false,
              onChanged: (_) => setState(() => _dirty = true),
              decoration: const InputDecoration(
                labelText: '账号 / 用户名',
                hintText: '输入 WebDAV 登录账号或邮箱',
                prefixIcon: Icon(Icons.person_outline_rounded, size: 20),
              ),
            ),
            const SizedBox(height: 12),

            // 密码 / 应用密码
            TextField(
              controller: _passwordCtrl,
              enabled: !busy,
              obscureText: _obscurePassword,
              autocorrect: false,
              enableSuggestions: false,
              onChanged: (_) => setState(() => _dirty = true),
              decoration: InputDecoration(
                labelText: '密码 / 应用密码',
                helperText: _preset.passwordHint,
                helperMaxLines: 2,
                prefixIcon: const Icon(Icons.key_outlined, size: 20),
                suffixIcon: IconButton(
                  tooltip: _obscurePassword ? '显示密码' : '隐藏密码',
                  icon: Icon(
                    _obscurePassword
                        ? Icons.visibility_outlined
                        : Icons.visibility_off_outlined,
                    size: 20,
                  ),
                  onPressed: () =>
                      setState(() => _obscurePassword = !_obscurePassword),
                ),
              ),
            ),
            const SizedBox(height: 12),

            // 远端同步目录
            TextField(
              controller: _remoteDirCtrl,
              enabled: !busy,
              autocorrect: false,
              onChanged: (_) => _markDirty(),
              decoration: const InputDecoration(
                labelText: '远端目录（可选）',
                hintText: WebDavConfig.defaultRemoteDir,
                helperText: '同步数据与 backups 快照文件夹将存放在该目录下',
                prefixIcon: Icon(Icons.folder_outlined, size: 20),
              ),
            ),
            const SizedBox(height: 16),
            const Divider(),
            const SizedBox(height: 14),

            // 端到端加密口令
            TextField(
              controller: _passphraseCtrl,
              enabled: !busy,
              obscureText: _obscurePassphrase,
              autocorrect: false,
              enableSuggestions: false,
              onChanged: (_) => _markDirty(),
              decoration: InputDecoration(
                labelText: '端到端加密口令',
                hintText: _rememberPassphrase
                    ? '设置或输入同步加密口令'
                    : '未开启记住口令，同步时将临时提示输入',
                helperText:
                    '数据在本地经 PBKDF2-SHA256 + AES-256-GCM 加密后上传，换机恢复须输入相同口令，遗忘无法找回。',
                helperMaxLines: 3,
                prefixIcon: const Icon(Icons.enhanced_encryption_outlined, size: 20),
                suffixIcon: IconButton(
                  tooltip: _obscurePassphrase ? '显示口令' : '隐藏口令',
                  icon: Icon(
                    _obscurePassphrase
                        ? Icons.visibility_outlined
                        : Icons.visibility_off_outlined,
                    size: 20,
                  ),
                  onPressed: () =>
                      setState(() => _obscurePassphrase = !_obscurePassphrase),
                ),
              ),
            ),
            const SizedBox(height: 8),

            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('在本机记住加密口令'),
              subtitle: const Text('开启后支持一键同步与启动自动同步；关闭后口令不落盘'),
              value: _rememberPassphrase,
              onChanged: busy
                  ? null
                  : (val) => setState(() {
                        _rememberPassphrase = val;
                        if (!val) _autoSyncOnStartup = false;
                        _dirty = true;
                      }),
            ),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('启动时静默自动同步'),
              subtitle: Text(
                _rememberPassphrase
                    ? '打开应用后后台双向同步（5 分钟内最多一次，离线不打扰）'
                    : '需先开启「在本机记住加密口令」',
              ),
              value: _rememberPassphrase && _autoSyncOnStartup,
              onChanged: busy || !_rememberPassphrase
                  ? null
                  : (val) => setState(() {
                        _autoSyncOnStartup = val;
                        _dirty = true;
                      }),
            ),
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: const Icon(Icons.history_rounded, size: 22),
              title: const Text('云端快照保留份数'),
              subtitle: Text('最多保留 $_maxSnapshots 份，超出后自动清理最早快照'),
              trailing: const Icon(Icons.chevron_right_rounded),
              onTap: busy ? null : _showMaxSnapshotsDialog,
            ),
            const SizedBox(height: 12),

            Row(
              children: [
                Expanded(
                  child: OutlinedButton.icon(
                    onPressed: busy ? null : _handleTestConnection,
                    icon: const Icon(Icons.wifi_tethering_rounded, size: 18),
                    label: const Text('测试连接'),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: FilledButton.icon(
                    onPressed: busy ? null : _handleSaveConfig,
                    icon: const Icon(Icons.save_outlined, size: 18),
                    label: Text(_dirty ? '保存配置 *' : '保存配置'),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildSnapshotsSection(
    BuildContext context,
    SyncState syncState,
    bool hasServerFields,
  ) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final busy = syncState.isBusy;
    final snapshots = syncState.snapshots;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(
              child: _buildSectionTitle(
                context,
                '云端加密快照（${snapshots.length}）',
              ),
            ),
            TextButton.icon(
              onPressed:
                  busy || !hasServerFields ? null : _handleRefreshSnapshots,
              icon: const Icon(Icons.refresh_rounded, size: 16),
              label: const Text('刷新'),
            ),
          ],
        ),
        const SizedBox(height: 6),
        Card(
          child: !hasServerFields
              ? Padding(
                  padding: const EdgeInsets.all(20),
                  child: Row(
                    children: [
                      Icon(
                        Icons.cloud_off_outlined,
                        color: colorScheme.onSurfaceVariant,
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Text(
                          '完成上方 WebDAV 连接配置后，可在此查看、恢复或清理云端历史加密快照。',
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: colorScheme.onSurfaceVariant,
                          ),
                        ),
                      ),
                    ],
                  ),
                )
              : snapshots.isEmpty
                  ? Padding(
                      padding: const EdgeInsets.all(20),
                      child: Row(
                        children: [
                          Icon(
                            Icons.inventory_2_outlined,
                            color: colorScheme.onSurfaceVariant,
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Text(
                              syncState.snapshotsLoaded
                                  ? '云端暂无历史快照，点击顶部「创建加密快照」即可生成时间点备份。'
                                  : '点击右上角「刷新」加载云端快照列表。',
                              style: theme.textTheme.bodySmall?.copyWith(
                                color: colorScheme.onSurfaceVariant,
                              ),
                            ),
                          ),
                        ],
                      ),
                    )
                  : ListView.separated(
                      shrinkWrap: true,
                      physics: const NeverScrollableScrollPhysics(),
                      itemCount: snapshots.length,
                      separatorBuilder: (_, _) => const Divider(height: 1),
                      itemBuilder: (ctx, index) {
                        final item = snapshots[index];
                        final timeLabel = item.lastModified != null
                            ? DateFormatter.formatFull(
                                item.lastModified!.toLocal(),
                              )
                            : item.fileName;
                        return ListTile(
                          leading: Icon(
                            Icons.lock_clock_outlined,
                            color: colorScheme.primary,
                          ),
                          title: Text(
                            timeLabel,
                            style: const TextStyle(
                              fontWeight: FontWeight.w500,
                              fontSize: 14,
                            ),
                          ),
                          subtitle: Text(
                            '${item.fileName} · ${item.formattedSize}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          trailing: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              TextButton(
                                onPressed: busy
                                    ? null
                                    : () => _handleRestoreFromSnapshot(item),
                                child: const Text('恢复'),
                              ),
                              IconButton(
                                tooltip: '删除快照',
                                icon: Icon(
                                  Icons.delete_outline_rounded,
                                  size: 20,
                                  color: colorScheme.onSurfaceVariant,
                                ),
                                onPressed: busy
                                    ? null
                                    : () => _handleDeleteSnapshot(item),
                              ),
                            ],
                          ),
                        );
                      },
                    ),
        ),
      ],
    );
  }

  Widget _buildSectionTitle(BuildContext context, String title) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 4),
      child: Text(
        title,
        style: TextStyle(
          fontSize: 12,
          fontWeight: FontWeight.w600,
          color: Theme.of(context).colorScheme.primary,
          letterSpacing: 0.5,
        ),
      ),
    );
  }
}
