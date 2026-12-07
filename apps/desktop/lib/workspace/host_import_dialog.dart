import 'dart:convert';
import 'package:flutter/material.dart';
import '../desktop_controls.dart';
import '../ui_palette.dart';
import 'host_import_controller.dart';
import 'library_widgets.dart';
import 'workspace_source.dart';

Future<WorkspaceHostImportReceipt?> showHostFileImport(
  BuildContext context,
  WorkspaceHostSource source,
  WorkspaceHostFilePicker picker, {
  String title = '导入主机记录',
  bool mergeMode = false,
}) => showDesktopDialog<WorkspaceHostImportReceipt>(
  context,
  builder: (_) => _HostFileImport(
    source: source,
    picker: picker,
    title: title,
    mergeMode: mergeMode,
  ),
);

Future<WorkspaceHostImportReceipt?> showHostPasteImport(
  BuildContext context,
  WorkspaceHostSource source, {
  String? hostHint,
}) => showDesktopDialog<WorkspaceHostImportReceipt>(
  context,
  builder: (_) => _HostPasteImport(source: source, hostHint: hostHint),
);

class _HostFileImport extends StatefulWidget {
  const _HostFileImport({
    required this.source,
    required this.picker,
    this.title = '导入主机记录',
    this.mergeMode = false,
  });
  final WorkspaceHostSource source;
  final WorkspaceHostFilePicker picker;
  final String title;
  final bool mergeMode;
  @override
  State<_HostFileImport> createState() => _HostFileImportState();
}

class _HostFileImportState extends State<_HostFileImport> {
  late final HostImportController m;
  @override
  void initState() {
    super.initState();
    m = HostImportController(widget.source)..addListener(_changed);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _pick();
    });
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  Future<void> _pick() async {
    final chosen = await m.pick(widget.picker);
    if (mounted && !chosen && m.file == null) Navigator.pop(context);
  }

  Future<void> _complete(Future<void> action) async {
    await action;
    if (mounted && m.result != null) Navigator.pop(context, m.result);
  }

  @override
  void dispose() {
    m.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = UiPalette.of(context), p = m.preview;
    return PopScope<WorkspaceHostImportReceipt>(
      canPop: !m.frozen,
      child: DesktopDialog(
        title: Text(widget.title),
        closeEnabled: !m.frozen,
        onClose: m.frozen ? null : () => Navigator.pop(context),
        content: SizedBox(
          width: 680,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (m.busy)
                const Padding(
                  padding: EdgeInsets.only(bottom: 16),
                  child: LinearProgressIndicator(),
                ),
              if (m.failure != null)
                Padding(
                  padding: const EdgeInsets.only(bottom: 16),
                  child: Text(
                    m.failure!.message,
                    style: libraryText(
                      context,
                      14,
                      color: c.danger,
                      height: 1.8,
                    ),
                  ),
                ),
              if (m.file case final file?) ...[
                Text(
                  file.name,
                  style: libraryText(context, 17, weight: FontWeight.w600),
                ),
                const SizedBox(height: 8),
                Text(
                  '${file.byteLength} 字节 · known_hosts',
                  style: libraryText(context, 13, color: c.muted),
                ),
              ],
              if (p != null) ...[
                const SizedBox(height: 14),
                SelectableText(
                  'SHA256 ${p.digest}',
                  style: libraryText(context, 12, color: c.muted),
                ),
                const SizedBox(height: 18),
                Text(
                  '${p.entries.length} 条主机记录',
                  style: libraryText(context, 15, weight: FontWeight.w600),
                ),
                const SizedBox(height: 8),
                Text(
                  widget.mergeMode
                      ? '将与已有受信任主机公钥清单合并，保留其他已录服务器；不会作废无关服务器的已批准 SSH 授权。'
                      : p.previous == null
                      ? '核对文件来源及每条公钥指纹后确认。'
                      : '将替换已导入的清单：${p.previous!.name}。请核对新旧来源；无关服务器的已批准 SSH 授权不会失效。',
                  style: libraryText(context, 13, color: c.muted, height: 1.8),
                ),
                for (final entry in p.entries.take(20))
                  Container(
                    padding: const EdgeInsets.symmetric(vertical: 14),
                    decoration: BoxDecoration(
                      border: Border(bottom: BorderSide(color: c.line)),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Text(
                          entry.pattern,
                          style: libraryText(
                            context,
                            14,
                            weight: FontWeight.w600,
                          ),
                        ),
                        const SizedBox(height: 5),
                        Text(
                          [
                            if (entry.marker != null) entry.marker!,
                            entry.keyType,
                          ].join(' · '),
                          style: libraryText(context, 12, color: c.muted),
                        ),
                        SelectableText(
                          entry.fingerprint,
                          style: libraryText(context, 13),
                        ),
                      ],
                    ),
                  ),
                if (p.entries.length > 20)
                  Text(
                    '另有 ${p.entries.length - 20} 条；确认作用于整份文件。',
                    style: libraryText(context, 13, color: c.muted),
                  ),
                const SizedBox(height: 18),
                Text(
                  '确认后将使用这份文件中的主机公钥。导入不代表允许资料访问或凭据使用。',
                  style: libraryText(context, 13, color: c.muted, height: 1.8),
                ),
              ],
            ],
          ),
        ),
        actions: [
          if (m.uncertain)
            DesktopButton(
              key: const ValueKey('host-import-reconcile'),
              onPressed: m.busy ? null : () => _complete(m.reconcile()),
              child: const Text('核对本次导入'),
            ),
          DesktopButton(
            key: const ValueKey('host-import-pick'),
            onPressed: m.frozen ? null : _pick,
            child: const Text('重新选择'),
          ),
          if (m.file != null)
            DesktopButton(
              key: const ValueKey('host-import-review'),
              onPressed: m.frozen ? null : m.review,
              child: const Text('重新读取'),
            ),
          DesktopButton(
            key: const ValueKey('host-import-cancel'),
            onPressed: m.frozen ? null : () => Navigator.pop(context),
            child: const Text('取消'),
          ),
          DesktopButton(
            key: const ValueKey('host-import-submit'),
            kind: DesktopButtonKind.primary,
            busy: m.busy && m.preview != null,
            onPressed: m.canSubmit ? () => _complete(m.submit()) : null,
            child: Text(widget.mergeMode ? '确认合并保存' : '确认导入文件'),
          ),
        ],
      ),
    );
  }
}

class _HostPasteImport extends StatefulWidget {
  const _HostPasteImport({required this.source, this.hostHint});
  final WorkspaceHostSource source;
  final String? hostHint;
  @override
  State<_HostPasteImport> createState() => _HostPasteImportState();
}

class _HostPasteImportState extends State<_HostPasteImport> {
  late final HostImportController m;
  final _input = TextEditingController();
  @override
  void initState() {
    super.initState();
    m = HostImportController(widget.source)..addListener(_changed);
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  Future<void> _previewPaste() async {
    final text = _input.text.trim();
    if (text.isEmpty) {
      setState(() {
        m.failure = const WorkspaceFailure(
          'invalid_ssh_known_hosts',
          '请先粘贴至少一条标准 known_hosts 主机公钥记录。',
        );
      });
      return;
    }
    final source = widget.source;
    if (source is! WorkspaceHostMergeSource) {
      setState(() {
        m.failure = const WorkspaceFailure('unsupported', '当前主机清单暂不支持增量粘贴合并。');
      });
      return;
    }
    final mergeSource = source as WorkspaceHostMergeSource;
    await m.pick(
      () => mergeSource.stageMerge('known_hosts', utf8.encode('$text\n')),
    );
  }

  Future<void> _complete(Future<void> action) async {
    await action;
    if (mounted && m.result != null) Navigator.pop(context, m.result);
  }

  @override
  void dispose() {
    _input.dispose();
    m.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = UiPalette.of(context), p = m.preview;
    return PopScope<WorkspaceHostImportReceipt>(
      canPop: !m.frozen,
      child: DesktopDialog(
        title: const Text('粘贴主机公钥'),
        closeEnabled: !m.frozen,
        onClose: m.frozen ? null : () => Navigator.pop(context),
        content: SizedBox(
          width: 680,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (m.busy)
                const Padding(
                  padding: EdgeInsets.only(bottom: 16),
                  child: LinearProgressIndicator(),
                ),
              Text(
                widget.hostHint == null
                    ? '粘贴一行或多行标准 known_hosts 记录（追加合并到受信任主机清单，不覆盖其他已录服务器）。'
                    : '为 ${widget.hostHint} 补录主机公钥：粘贴标准 known_hosts 记录后将增量合并到受信任主机清单，不覆盖其他已录服务器。',
                style: libraryText(context, 13, color: c.muted, height: 1.8),
              ),
              const SizedBox(height: 12),
              DesktopTextField(
                key: const ValueKey('host-paste-input'),
                controller: _input,
                enabled: !m.frozen,
                minLines: 3,
                maxLines: 6,
                decoration: const InputDecoration(
                  labelText: 'known_hosts 公钥条目',
                  hintText:
                      '例如：203.0.113.10 ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAA...',
                ),
              ),
              if (m.failure != null)
                Padding(
                  padding: const EdgeInsets.only(top: 12),
                  child: Text(
                    m.failure!.message,
                    key: const ValueKey('host-paste-error'),
                    style: libraryText(
                      context,
                      13,
                      color: c.danger,
                      height: 1.8,
                    ),
                  ),
                ),
              if (p != null) ...[
                const SizedBox(height: 18),
                Text(
                  '合并后共 ${p.entries.length} 条主机记录',
                  style: libraryText(context, 15, weight: FontWeight.w600),
                ),
                const SizedBox(height: 8),
                for (final entry in p.entries.take(12))
                  Container(
                    padding: const EdgeInsets.symmetric(vertical: 10),
                    decoration: BoxDecoration(
                      border: Border(bottom: BorderSide(color: c.line)),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Text(
                          entry.pattern,
                          style: libraryText(
                            context,
                            14,
                            weight: FontWeight.w600,
                          ),
                        ),
                        const SizedBox(height: 4),
                        SelectableText(
                          '${entry.keyType} · ${entry.fingerprint}',
                          style: libraryText(context, 12, color: c.muted),
                        ),
                      ],
                    ),
                  ),
                if (p.entries.length > 12)
                  Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: Text(
                      '另有 ${p.entries.length - 12} 条记录。',
                      style: libraryText(context, 12, color: c.muted),
                    ),
                  ),
              ],
            ],
          ),
        ),
        actions: [
          if (m.uncertain)
            DesktopButton(
              key: const ValueKey('host-paste-reconcile'),
              onPressed: m.busy ? null : () => _complete(m.reconcile()),
              child: const Text('核对本次保存'),
            ),
          DesktopButton(
            key: const ValueKey('host-paste-preview'),
            onPressed: m.frozen ? null : _previewPaste,
            child: const Text('校验并预览'),
          ),
          DesktopButton(
            key: const ValueKey('host-paste-cancel'),
            onPressed: m.frozen ? null : () => Navigator.pop(context),
            child: const Text('取消'),
          ),
          DesktopButton(
            key: const ValueKey('host-paste-submit'),
            kind: DesktopButtonKind.primary,
            busy: m.busy && m.preview != null,
            onPressed: m.canSubmit ? () => _complete(m.submit()) : null,
            child: const Text('确认合并保存'),
          ),
        ],
      ),
    );
  }
}
