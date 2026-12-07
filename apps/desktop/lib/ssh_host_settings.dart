import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:info_core/info_core.dart';
import 'credential_files.dart';
import 'prototype_dialog.dart';
import 'prototype_ui.dart';
import 'settings_controls.dart';
import 'ui.dart';

class SshHostSettings extends StatefulWidget {
  const SshHostSettings({super.key, required this.owner, required this.files});
  final OwnerAccess owner;
  final CredentialFilePicker files;
  @override
  State<SshHostSettings> createState() => _SshHostSettingsState();
}

class _SshHostSettingsState extends State<SshHostSettings> {
  bool _busy = false;
  String? _error, _message;
  Future<void> _import() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
      _message = null;
    });
    try {
      final file = await widget.files.choose();
      if (file == null || !mounted) return;
      validateSshKnownHosts(file.name, file.bytes);
      final snapshot = SshHostTrustSnapshot(
        id: 'preview',
        name: file.name,
        bytes: file.bytes,
        confirmedAt: DateTime.now(),
      );
      final hosts = const LineSplitter()
          .convert(utf8.decode(file.bytes))
          .map((v) => v.trim())
          .where((v) => v.isNotEmpty && !v.startsWith('#'))
          .map((line) {
            final parts = line.split(RegExp(r'\s+'));
            return parts[parts.first.startsWith('@') ? 1 : 0];
          })
          .toSet()
          .toList();
      final confirmed = await showDialog<bool>(
        context: context,
        barrierColor: const Color(0x4f241b27),
        builder: (context) => PrototypeDialog(
          width: 650,
          title: '确认 SSH 主机记录',
          onClose: () => Navigator.pop(context, false),
          body: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                '请先通过可信来源核对这些主机及文件指纹。导入不会连接服务器或自动信任扫描结果。',
                style: prototypeText(context, 14, height: 1.9),
              ),
              const SizedBox(height: 18),
              Text(
                file.name,
                style: prototypeText(context, 14, weight: FontWeight.w600),
              ),
              const SizedBox(height: 10),
              SelectableText(
                '${hosts.take(12).join('\n')}${hosts.length > 12 ? '\n另有 ${hosts.length - 12} 个主机条目，请核对完整源文件。' : ''}',
                style: prototypeText(
                  context,
                  13,
                  family: 'Consolas',
                  height: 1.9,
                ),
              ),
              const SizedBox(height: 14),
              SelectableText(
                '文件 SHA256\n${snapshot.sha256}',
                style: prototypeText(
                  context,
                  12,
                  family: 'Consolas',
                  height: 1.9,
                ),
              ),
              const SizedBox(height: 18),
              const SettingsNotice(
                '受信任主机公钥清单',
                '确认后将使用这份清单中的主机公钥校验服务器身份。增删单台主机公钥不会作废其他无关服务器的已批准 SSH 授权。',
                marginTop: 0,
              ),
            ],
          ),
          actions: [
            TextButton(
              style: prototypeSecondary(context),
              onPressed: () => Navigator.pop(context, false),
              child: const Text('返回核对'),
            ),
            TextButton(
              style: prototypePrimary(context),
              onPressed: () => Navigator.pop(context, true),
              child: const Text('确认并启用'),
            ),
          ],
        ),
      );
      if (confirmed == true) {
        await widget.owner.configureSshKnownHosts(file.name, file.bytes);
        if (mounted) setState(() => _message = '受信任主机公钥清单已更新。');
      }
    } on Object {
      if (mounted) setState(() => _error = '未能导入主机记录。请检查文件内容和本机存储，原有确认记录保持不变。');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _clear() async {
    final yes = await showDialog<bool>(
      context: context,
      barrierColor: const Color(0x4f241b27),
      builder: (context) => PrototypeDialog(
        width: 550,
        title: '清除 SSH 主机记录',
        onClose: () => Navigator.pop(context, false),
        body: const QuietNotice(
          '清除后，如未开启「同时信任本机连过的 SSH 服务器」，新的 SSH 申请将被拒绝；已启动会话不受影响。',
          warning: true,
        ),
        actions: [
          TextButton(
            style: prototypeSecondary(context),
            onPressed: () => Navigator.pop(context, false),
            child: const Text('返回'),
          ),
          TextButton(
            style: prototypePrimary(context),
            onPressed: () => Navigator.pop(context, true),
            child: const Text('确认清除'),
          ),
        ],
      ),
    );
    if (yes != true || !mounted) return;
    setState(() {
      _busy = true;
      _error = null;
      _message = null;
    });
    try {
      await widget.owner.clearSshKnownHosts();
      if (mounted) setState(() => _message = '已清除，重新确认主机记录后可提交新的 SSH 申请。');
    } on Object {
      if (mounted) setState(() => _error = '未能清除，请检查本机存储后重试。');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _setAllowLocal(bool value) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
      _message = null;
    });
    try {
      await widget.owner.setSshAllowLocalKnownHosts(value);
      if (mounted) {
        setState(
          () => _message = value
              ? '已开启：连接 SSH 时将同时信任本机 ~/.ssh/known_hosts 中记录过的服务器。'
              : '已关闭：仅使用上方知予保存的受信任主机公钥清单。',
        );
      }
    } on Object {
      if (mounted) setState(() => _error = '未能保存设置，请重试。');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final trust = widget.owner.sshKnownHosts;
    final allowLocal = widget.owner.sshAllowLocalKnownHosts;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SettingsRow(
          '受信任主机公钥清单',
          trust == null
              ? '尚未导入清单。若未开启下方本机兼容开关，SSH 申请会被拒绝，其他凭据接收方式不受影响。'
              : '${trust.name}\n更新于 ${trust.confirmedAt.toLocal().toString().split('.').first}',
          first: true,
          control: settingsAction(
            context,
            trust == null ? '导入主机记录' : '替换主机记录',
            _busy ? null : _import,
            primary: true,
          ),
        ),
        SettingsRow(
          '同时信任本机连过的 SSH 服务器',
          '开启后，连接 SSH 时会同时参考本机 ~/.ssh/known_hosts 里你平时终端连过的服务器，无需逐台重复导入；仍保持严格主机公钥校验，且仅对当前电脑生效。',
          control: Switch(
            value: allowLocal,
            onChanged: _busy ? null : _setAllowLocal,
          ),
        ),
        if (trust != null)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 18),
            child: SelectableText(
              '文件指纹 ${trust.sha256}',
              style: prototypeText(
                context,
                12,
                family: 'Consolas',
                height: 1.9,
                color: UiPalette.of(context).muted,
              ),
            ),
          ),
        const SettingsNotice(
          '严格主机公钥校验',
          'SSH 连接始终启用严格主机校验：陌生主机或主机公钥变化时直接拦截；增删单台主机公钥不会影响其他无关服务器的已批准 SSH 授权。',
          icon: PrototypeIconGlyph.shield,
        ),
        if (trust != null)
          Padding(
            padding: const EdgeInsets.only(top: 18),
            child: Align(
              alignment: Alignment.centerLeft,
              child: settingsAction(context, '清除主机记录', _busy ? null : _clear),
            ),
          ),
        if (_error != null) SettingsNotice('主机记录未保存', _error!, error: true),
        if (_message != null)
          Padding(
            padding: const EdgeInsets.only(top: 16),
            child: Text(
              _message!,
              style: prototypeText(context, 13, height: 1.9),
            ),
          ),
      ],
    );
  }
}
