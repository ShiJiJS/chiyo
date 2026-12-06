import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:info_core/new_file_publish.dart';

String chiyoIntegrationDescriptorPath() {
  if (Platform.isMacOS) {
    final home = Platform.environment['HOME'];
    if (home == null || home.isEmpty) {
      throw const FormatException('Missing home');
    }
    return '$home/Library/Application Support/Chiyo/cli/integration.json';
  }
  if (Platform.isWindows) {
    final base = Platform.environment['LOCALAPPDATA'];
    if (base == null || base.isEmpty) {
      throw const FormatException('Missing local data');
    }
    return '$base/Chiyo/CLI/integration.json';
  }
  throw const FormatException('Unsupported platform');
}

/// Registers only public paths and hashes for the generic `chiyo` CLI bundle.
Future<Map<String, Object?>> registerChiyoCliRuntime(
  Directory bundle, {
  File? descriptor,
}) async {
  final root = Directory(await bundle.resolveSymbolicLinks());
  final suffix = Platform.isWindows ? '.exe' : '';
  final binaries = ['chiyo$suffix', 'info-runtime-worker$suffix'];
  final skillRoots = [
    Directory.fromUri(root.uri.resolve('template')),
    Directory.fromUri(root.uri.resolve('skills/agent-info-access')),
  ];
  final candidates = <Directory>[];
  for (final candidate in skillRoots) {
    if (await candidate.exists()) candidates.add(candidate);
  }
  if (candidates.length != 1) {
    throw const FormatException('Ambiguous or missing Skill');
  }
  final skill = candidates.single;
  final expectedSkillPath = skill.path;
  if (await skill.resolveSymbolicLinks() != expectedSkillPath) {
    throw const FormatException('Redirected Skill');
  }
  final files = <String>[...binaries];
  if (await File('${root.path}/macos-tools-source.json').exists()) {
    files.add('macos-tools-source.json');
  }
  final prefix = '${root.path}${Platform.pathSeparator}';
  await for (final entry in skill.list(recursive: true, followLinks: false)) {
    final type = await FileSystemEntity.type(entry.path, followLinks: false);
    final relative = entry.path.substring(prefix.length).replaceAll('\\', '/');
    final local = entry.path
        .substring(skill.path.length + 1)
        .replaceAll('\\', '/');
    if (type == FileSystemEntityType.directory && local == 'references') {
      continue;
    }
    if (type != FileSystemEntityType.file ||
        !(local == 'SKILL.md' ||
            RegExp(r'^references/[A-Za-z0-9._-]+\.md$').hasMatch(local))) {
      throw const FormatException('Unexpected Skill material');
    }
    files.add(relative);
  }
  final skillRelative =
      '${skill.path.substring(prefix.length).replaceAll('\\', '/')}/SKILL.md';
  if (!files.contains(skillRelative)) {
    throw const FormatException('Missing Skill');
  }
  final rows = <Map<String, Object?>>[];
  for (final relative in files..sort()) {
    final file = File('${root.path}/$relative');
    if (await FileSystemEntity.type(file.path, followLinks: false) !=
            FileSystemEntityType.file ||
        !(await file.resolveSymbolicLinks()).startsWith(prefix)) {
      throw const FormatException('Missing or redirected program');
    }
    final size = await file.length();
    if (size < 1 || size > 128 * 1024 * 1024) {
      throw const FormatException('Invalid program size');
    }
    rows.add({
      'path': relative,
      'bytes': size,
      'sha256': (await sha256.bind(file.openRead()).first).toString(),
    });
  }
  final registration = <String, Object?>{
    'schemaVersion': 3,
    'bundleDirectory': root.path,
    'cliPath': '${root.path}/${binaries[0]}',
    'workerPath': '${root.path}/${binaries[1]}',
    'skillPath': '${root.path}/$skillRelative',
    'files': rows,
  };
  final target = descriptor ?? File(chiyoIntegrationDescriptorPath());
  if (target.uri.pathSegments.last != 'integration.json') {
    throw const FormatException('Not a runtime descriptor');
  }
  final targetType = await FileSystemEntity.type(
    target.path,
    followLinks: false,
  );
  if (targetType != FileSystemEntityType.notFound) {
    if (targetType != FileSystemEntityType.file ||
        await target.length() > 262144) {
      throw const FormatException('Unsafe existing descriptor');
    }
  }
  await target.parent.create(recursive: true);
  final staging = await target.parent.createTemp('.integration-');
  try {
    final staged = File('${staging.path}/integration.json');
    await staged.writeAsString(
      '${const JsonEncoder.withIndent('  ').convert(registration)}\n',
      flush: true,
    );
    await publishReplacingFile(staged.path, target.absolute.path);
  } finally {
    if (await staging.exists()) await staging.delete(recursive: true);
  }
  return registration;
}

/// Handles `chiyo runtime register <bundleDir> [--descriptor <path>]`.
Future<({Map<String, Object?> output, int exitCode})> chiyoRuntimeCommand(
  List<String> args,
) async {
  ({Map<String, Object?> output, int exitCode}) invalid() => (
    output: const {
      'schemaVersion': 1,
      'ok': false,
      'error': {
        'code': 'invalid_usage',
        'message':
            '用法：chiyo runtime register <bundleDir> [--descriptor <path>]',
      },
    },
    exitCode: 2,
  );
  if (args.length < 3 || args[0] != 'runtime' || args[1] != 'register') {
    return invalid();
  }
  String? bundleDir;
  String? descriptorPath;
  for (var i = 2; i < args.length; i++) {
    final arg = args[i];
    if (arg == '--descriptor') {
      if (descriptorPath != null || i + 1 >= args.length) return invalid();
      final value = args[++i];
      if (value.isEmpty) return invalid();
      descriptorPath = value;
      continue;
    }
    if (arg.startsWith('-') || bundleDir != null || arg.isEmpty) {
      return invalid();
    }
    bundleDir = arg;
  }
  if (bundleDir == null) return invalid();
  try {
    final registration = await registerChiyoCliRuntime(
      Directory(bundleDir),
      descriptor: descriptorPath == null ? null : File(descriptorPath),
    );
    return (
      output: {'schemaVersion': 1, 'ok': true, 'data': registration},
      exitCode: 0,
    );
  } on Object {
    return (
      output: const {
        'schemaVersion': 1,
        'ok': false,
        'error': {
          'code': 'registration_failed',
          'message': '无法登记当前 CLI 运行包；请核对目录内容完整性。',
        },
      },
      exitCode: 1,
    );
  }
}
