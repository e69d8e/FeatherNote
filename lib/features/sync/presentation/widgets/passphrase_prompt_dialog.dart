import 'package:flutter/material.dart';

/// 临时端到端加密口令输入对话框
///
/// 当用户关闭「记住加密口令」时，在同步、备份或恢复前弹出此对话框临时索取口令；
/// 内部持有 [TextEditingController]，释放时机跟随路由销毁，避免退出动画期间报错。
Future<String?> showPassphrasePromptDialog(
  BuildContext context, {
  String title = '输入端到端加密口令',
  String description = '口令仅用于本次本地加解密，不会上传到服务器。',
  String confirmLabel = '继续',
}) {
  return showDialog<String>(
    context: context,
    builder: (_) => _PassphrasePromptDialog(
      title: title,
      description: description,
      confirmLabel: confirmLabel,
    ),
  );
}

class _PassphrasePromptDialog extends StatefulWidget {
  final String title;
  final String description;
  final String confirmLabel;

  const _PassphrasePromptDialog({
    required this.title,
    required this.description,
    required this.confirmLabel,
  });

  @override
  State<_PassphrasePromptDialog> createState() =>
      _PassphrasePromptDialogState();
}

class _PassphrasePromptDialogState extends State<_PassphrasePromptDialog> {
  final _controller = TextEditingController();
  bool _obscure = true;
  String? _errorText;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _submit() {
    final value = _controller.text;
    if (value.isEmpty) {
      setState(() => _errorText = '请输入加密口令');
      return;
    }
    Navigator.pop(context, value);
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Row(
        children: [
          const Icon(Icons.lock_outline_rounded, size: 20),
          const SizedBox(width: 8),
          Expanded(child: Text(widget.title)),
        ],
      ),
      content: SizedBox(
        width: 380,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              widget.description,
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                  ),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _controller,
              autofocus: true,
              obscureText: _obscure,
              onChanged: (_) {
                if (_errorText != null) setState(() => _errorText = null);
              },
              onSubmitted: (_) => _submit(),
              decoration: InputDecoration(
                hintText: '输入端到端加密口令',
                errorText: _errorText,
                suffixIcon: IconButton(
                  tooltip: _obscure ? '显示口令' : '隐藏口令',
                  icon: Icon(
                    _obscure
                        ? Icons.visibility_outlined
                        : Icons.visibility_off_outlined,
                  ),
                  onPressed: () => setState(() => _obscure = !_obscure),
                ),
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: _submit,
          child: Text(widget.confirmLabel),
        ),
      ],
    );
  }
}
