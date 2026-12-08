import 'dart:io';
import 'package:info_core/info_core.dart';
import 'ssh_session_transport.dart';

// -o values pass through OpenSSH's config parser after native argv parsing.
// Keep each path one config value. Only UserKnownHostsFile expands tokens.
String _configPath(String value, {bool expandTokens = false}) {
  var path = Platform.isWindows ? value.replaceAll('\\', '/') : value;
  if (expandTokens) path = path.replaceAll('%', '%%');
  return '"${path.replaceAll('\\', '\\\\').replaceAll('"', '\\"')}"';
}

const _strippedSshEnvironmentKeys = <String>{
  'chiyo_session_token',
  'ssh_askpass',
  'ssh_askpass_require',
  'chiyo_ssh_socket',
  'chiyo_ssh_askpass_pipe',
};

String? _lookupEnvCaseInsensitive(Map<String, String> env, String key) {
  final target = key.toLowerCase();
  for (final entry in env.entries) {
    if (entry.key.toLowerCase() == target) return entry.value;
  }
  return null;
}

/// Preserves standard user environment (including HOME/USERPROFILE/PATH/SSH_AUTH_SOCK)
/// so OpenSSH can read ~/.ssh/config and run ProxyJump/ProxyCommand helpers, while
/// stripping Chiyo session tokens and stale askpass hooks.
Map<String, String> buildSshSessionEnvironment(
  Map<String, String> baseEnvironment, {
  bool? isWindows,
  String? fallbackTempPath,
}) {
  final windows = isWindows ?? Platform.isWindows;
  final tempPath = fallbackTempPath ?? Directory.systemTemp.path;
  final result = <String, String>{};
  final seenLower = <String>{};

  for (final entry in baseEnvironment.entries) {
    final key = entry.key;
    final value = entry.value;
    if (key.isEmpty ||
        key.contains('=') ||
        key.contains('\u0000') ||
        value.contains('\u0000')) {
      continue;
    }
    final lower = key.toLowerCase();
    if (_strippedSshEnvironmentKeys.contains(lower)) continue;
    if (windows && !seenLower.add(lower)) continue;
    result[key] = value;
    seenLower.add(lower);
  }

  if (windows) {
    final system = _lookupEnvCaseInsensitive(result, 'SystemRoot');
    final programData = _lookupEnvCaseInsensitive(result, 'ProgramData');
    if (programData == null || programData.isEmpty) {
      throw const SshTransportFailure('ssh_windows_programdata_missing');
    }
    if (!seenLower.contains('systemroot') &&
        system != null &&
        system.isNotEmpty) {
      result['SystemRoot'] = system;
      seenLower.add('systemroot');
    }
    if (!seenLower.contains('windir') && system != null && system.isNotEmpty) {
      result['WINDIR'] = system;
      seenLower.add('windir');
    }
    if ((!seenLower.contains('path') ||
            (_lookupEnvCaseInsensitive(result, 'PATH')?.isEmpty ?? true)) &&
        system != null &&
        system.isNotEmpty) {
      result['PATH'] = '$system\\System32';
      seenLower.add('path');
    }
    if (!seenLower.contains('temp')) {
      result['TEMP'] = tempPath;
      seenLower.add('temp');
    }
    if (!seenLower.contains('tmp')) {
      result['TMP'] = tempPath;
      seenLower.add('tmp');
    }
  } else {
    if (!seenLower.contains('path') ||
        (_lookupEnvCaseInsensitive(result, 'PATH')?.isEmpty ?? true)) {
      result['PATH'] =
          '/usr/bin:/bin:/usr/sbin:/sbin:/usr/local/bin:/opt/homebrew/bin';
    }
    if (!seenLower.contains('lang')) {
      result['LANG'] = 'C.UTF-8';
    }
    if (!seenLower.contains('tmpdir')) {
      result['TMPDIR'] = tempPath;
    }
  }
  return result;
}

String? _posixPasswdHomeDir({
  required bool isMacOS,
  required bool isLinux,
}) {
  if (!isMacOS && !isLinux) return null;
  try {
    final res = Process.runSync(
      '/usr/bin/id',
      const ['-P'],
      stdoutEncoding: const SystemEncoding(),
      stderrEncoding: const SystemEncoding(),
    );
    if (res.exitCode != 0) return null;
    final line = (res.stdout as String).trim().split('\n').firstOrNull;
    if (line == null || line.isEmpty) return null;
    // `id -P` outputs colon-delimited passwd fields; home directory is field 8.
    final fields = line.split(':');
    if (fields.length < 9) return null;
    final dir = fields[8].trim();
    return dir.isEmpty ? null : dir;
  } on Object {
    return null;
  }
}

/// Returns the default local OpenSSH user known_hosts path (`~/.ssh/known_hosts`),
/// falling back to the OS user home directory when `HOME`/`USERPROFILE` is absent.
String? defaultLocalKnownHostsPath({
  Map<String, String>? environment,
  bool? isWindows,
  bool? isMacOS,
  bool? isLinux,
  String? Function()? posixHomeResolver,
}) {
  final env = environment ?? Platform.environment;
  final windows = isWindows ?? Platform.isWindows;
  final macos = isMacOS ?? Platform.isMacOS;
  final linux = isLinux ?? Platform.isLinux;
  final rawHome = windows
      ? (env['USERPROFILE'] ?? env['HOME'])
      : (env['HOME'] ??
            (posixHomeResolver ??
                () => _posixPasswdHomeDir(isMacOS: macos, isLinux: linux))());
  if (rawHome == null || rawHome.trim().isEmpty) return null;
  final home = rawHome.trim();
  final sep = windows ? '\\' : '/';
  final normalized = home.endsWith(sep)
      ? home.substring(0, home.length - 1)
      : home;
  return '$normalized$sep.ssh${sep}known_hosts';
}

/// Reads the user's local `~/.ssh/known_hosts` bytes (up to 1 MiB) for read-only
/// OpenSSH host verification when the owner explicitly enabled local known_hosts
/// fallback. Returns empty bytes if missing or unreadable, and never modifies it.
Future<List<int>> readLocalKnownHostsBytes({String? path}) async {
  final resolved = path ?? defaultLocalKnownHostsPath();
  if (resolved == null) return const [];
  try {
    final file = File(resolved);
    final stat = await file.stat();
    if (stat.type != FileSystemEntityType.file ||
        stat.size <= 0 ||
        stat.size > 1048576) {
      return const [];
    }
    return await file.readAsBytes();
  } on Object {
    return const [];
  }
}

/// Config and target arguments are constructed here, never appended by Agents.
/// User ~/.ssh/config, ProxyJump, ProxyCommand and ssh-agent remain enabled;
/// OpenSSH opens a native remote PTY login shell with zero remote Python helper.
SshTransportLaunch sshSessionLaunch({
  required SshSessionTarget target,
  required String executable,
  required String knownHostsPath,
  required String globalKnownHostsPath,
  String? privateKeyPath,
  Map<String, String>? baseEnvironment,
  Future<void> Function(int processId, String processIdentity)?
  onProcessCreated,
  required SshLoginChallengeHandler onLoginChallenge,
}) {
  if (!File(executable).isAbsolute ||
      !File(knownHostsPath).isAbsolute ||
      !File(globalKnownHostsPath).isAbsolute ||
      (target.authentication == 'publickey') != (privateKeyPath != null)) {
    throw const SshTransportFailure('invalid_ssh_launch');
  }
  final environment = buildSshSessionEnvironment(
    baseEnvironment ?? Platform.environment,
  );
  // Request a minimal non-ANSI terminal so remote shells suppress bracketed
  // paste and control-sequence noise while retaining full PTY semantics.
  environment.removeWhere((key, _) => key.toLowerCase() == 'term');
  environment['TERM'] = 'dumb';
  return SshTransportLaunch(
    executable: executable,
    arguments: [
      '-tt',
      '-p',
      '${target.port}',
      '-oStrictHostKeyChecking=yes',
      '-oUserKnownHostsFile=${_configPath(knownHostsPath, expandTokens: true)}',
      '-oGlobalKnownHostsFile=${_configPath(globalKnownHostsPath)}',
      '-oNumberOfPasswordPrompts=1',
      '-oControlMaster=no',
      '-oControlPath=none',
      '-oClearAllForwardings=yes',
      '-oForwardAgent=no',
      '-oForwardX11=no',
      '-oPermitLocalCommand=no',
      '-oConnectTimeout=15',
      '-oServerAliveInterval=15',
      '-oServerAliveCountMax=2',
      if (target.authentication == 'password') ...[
        '-oPreferredAuthentications=password,keyboard-interactive',
        '-oPubkeyAuthentication=no',
        '-oPasswordAuthentication=yes',
        '-oKbdInteractiveAuthentication=yes',
      ] else ...[
        '-oIdentitiesOnly=yes',
        '-oPreferredAuthentications=publickey',
        '-oPasswordAuthentication=no',
        '-oKbdInteractiveAuthentication=no',
        '-oPubkeyAuthentication=yes',
        '-i',
        privateKeyPath!,
      ],
      '--',
      '${target.user}@${target.host}',
    ],
    environment: environment,
    onProcessCreated: onProcessCreated,
    onLoginChallenge: onLoginChallenge,
  );
}
