import 'dart:io';
import 'package:info_core/info_core.dart' as core;
import '../information_files.dart';
import 'workspace_source.dart';

class SelectedHostFile {
  SelectedHostFile(this.name, List<int> bytes)
    : bytes = List.unmodifiable(bytes);
  final String name;
  final List<int> bytes;
}

/// Read only the explicitly selected public known_hosts file. A stable bounded
/// read and original format validation precede either local or remote staging.
Future<SelectedHostFile?> selectHostFile(InformationFilePicker picker) async {
  final path = await picker.choose();
  if (path == null) return null;
  final file = File(path);
  final before = await file.stat();
  if (before.type != FileSystemEntityType.file ||
      before.size < 1 ||
      before.size > 1048576) {
    throw const WorkspaceFailure(
      'invalid_file',
      '请选择不超过1MB的 known_hosts 普通文件。',
    );
  }
  final bytes = <int>[];
  await for (final chunk in file.openRead()) {
    if (bytes.length + chunk.length > 1048576) {
      throw const WorkspaceFailure('invalid_file', '文件超过1MB。');
    }
    bytes.addAll(chunk);
  }
  final after = await file.stat();
  if (before.size != after.size ||
      before.modified != after.modified ||
      bytes.length != before.size) {
    throw const WorkspaceFailure('conflict', '读取期间文件已变化，请重新选择。');
  }
  final name = file.uri.pathSegments.last;
  try {
    core.validateSshKnownHosts(name, bytes);
  } on core.AccessFailure {
    throw const WorkspaceFailure('invalid_file', '文件不是有效的 known_hosts 主机记录。');
  }
  return SelectedHostFile(name, bytes);
}

/// Resolves the current user's default `~/.ssh/known_hosts` path without
/// touching the network.
String? localKnownHostsPath({
  Map<String, String>? environment,
  bool? isWindows,
}) {
  final env = environment ?? Platform.environment;
  final windows = isWindows ?? Platform.isWindows;
  final home = windows
      ? (env['USERPROFILE'] ?? env['HOME'])
      : env['HOME'];
  if (home == null || home.trim().isEmpty) return null;
  final sep = windows ? '\\' : '/';
  final normalized = home.endsWith(sep)
      ? home.substring(0, home.length - 1)
      : home;
  return '$normalized$sep.ssh${sep}known_hosts';
}

/// Reads and validates the current user's `~/.ssh/known_hosts` file for
/// explicit preview-and-merge import. Never probes any server over the network.
Future<SelectedHostFile> readLocalKnownHostsFile({String? path}) async {
  final resolved = path ?? localKnownHostsPath();
  if (resolved == null) {
    throw const WorkspaceFailure('not_found', '无法定位本机用户目录，请改用「导入 known_hosts」手动选择文件。');
  }
  final file = File(resolved);
  final before = await file.stat();
  if (before.type != FileSystemEntityType.file) {
    throw const WorkspaceFailure(
      'not_found',
      '本机尚未生成 ~/.ssh/known_hosts 文件（或路径不是普通文件）。可先用终端连一次目标服务器，或点击「粘贴主机公钥」手动录入。',
    );
  }
  if (before.size < 1 || before.size > 1048576) {
    throw const WorkspaceFailure(
      'invalid_file',
      '本机 ~/.ssh/known_hosts 为空或超过 1MB，请改用「粘贴主机公钥」录入所需条目。',
    );
  }
  final bytes = <int>[];
  await for (final chunk in file.openRead()) {
    if (bytes.length + chunk.length > 1048576) {
      throw const WorkspaceFailure('invalid_file', '本机 ~/.ssh/known_hosts 超过 1MB。');
    }
    bytes.addAll(chunk);
  }
  try {
    core.validateSshKnownHosts('known_hosts', bytes);
  } on core.AccessFailure {
    throw const WorkspaceFailure(
      'invalid_file',
      '本机 ~/.ssh/known_hosts 不包含受支持的主机公钥条目，请核对文件内容。',
    );
  }
  return SelectedHostFile('~/.ssh/known_hosts', bytes);
}
