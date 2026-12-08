@TestOn('windows || mac-os')
library;

import 'dart:convert';
import 'dart:io';

import 'package:info_cli/ssh_session_launch.dart';
import 'package:info_core/info_core.dart';
import 'package:test/test.dart';

void main() {
  final executable = Platform.isWindows
      ? '${Platform.environment['SystemRoot']}\\System32\\OpenSSH\\ssh.exe'
      : '/usr/bin/ssh';

  test(
    'does not block ~/.ssh/config, ProxyJump, ProxyCommand, or ssh-agent and scopes IdentitiesOnly to publickey',
    () async {
      final root = await Directory.systemTemp.createTemp('ssh-launch-args-');
      addTearDown(() => root.delete(recursive: true));
      final globalHosts = await File(
        '${root.path}/global_known_hosts',
      ).writeAsString('');
      final hosts = '${root.path}/known_hosts';
      final key = '${root.path}/private_key';

      final pubkeyLaunch = sshSessionLaunch(
        target: SshSessionTarget(
          host: 'my-jump-box',
          port: 2222,
          user: 'deploy',
          authentication: 'publickey',
          credentialUse: 'login',
          validity: 'session',
        ),
        executable: executable,
        knownHostsPath: hosts,
        globalKnownHostsPath: globalHosts.path,
        privateKeyPath: key,
        onLoginChallenge: (_) async => null,
      );
      expect(pubkeyLaunch.arguments, contains('-tt'));
      expect(pubkeyLaunch.arguments, isNot(contains('-T')));
      expect(
        pubkeyLaunch.arguments.any((arg) => arg.contains('python3')),
        isFalse,
      );
      expect(pubkeyLaunch.arguments.last, 'deploy@my-jump-box');
      expect(pubkeyLaunch.environment['TERM'], 'dumb');
      expect(pubkeyLaunch.arguments, isNot(contains('-F')));
      expect(pubkeyLaunch.arguments, isNot(contains('-oProxyJump=none')));
      expect(pubkeyLaunch.arguments, isNot(contains('-oProxyCommand=none')));
      expect(pubkeyLaunch.arguments, isNot(contains('-oIdentityAgent=none')));
      expect(pubkeyLaunch.arguments, contains('-oIdentitiesOnly=yes'));
      expect(
        pubkeyLaunch.arguments,
        contains('-oKbdInteractiveAuthentication=no'),
      );
      expect(
        pubkeyLaunch.arguments[pubkeyLaunch.arguments.indexOf('-i') + 1],
        key,
      );

      final passwordLaunch = sshSessionLaunch(
        target: SshSessionTarget(
          host: 'my-jump-box',
          port: 22,
          user: 'deploy',
          authentication: 'password',
          credentialUse: 'login',
          validity: 'session',
        ),
        executable: executable,
        knownHostsPath: hosts,
        globalKnownHostsPath: globalHosts.path,
        onLoginChallenge: (_) async => null,
      );
      expect(passwordLaunch.arguments, contains('-tt'));
      expect(passwordLaunch.arguments, isNot(contains('-T')));
      expect(
        passwordLaunch.arguments.any((arg) => arg.contains('python3')),
        isFalse,
      );
      expect(passwordLaunch.arguments.last, 'deploy@my-jump-box');
      expect(passwordLaunch.environment['TERM'], 'dumb');
      expect(passwordLaunch.arguments, isNot(contains('-F')));
      expect(passwordLaunch.arguments, isNot(contains('-oProxyJump=none')));
      expect(passwordLaunch.arguments, isNot(contains('-oProxyCommand=none')));
      expect(passwordLaunch.arguments, isNot(contains('-oIdentityAgent=none')));
      expect(passwordLaunch.arguments, isNot(contains('-oIdentitiesOnly=yes')));
      expect(
        passwordLaunch.arguments,
        isNot(contains('-oKbdInteractiveAuthentication=no')),
      );
      expect(
        passwordLaunch.arguments,
        contains('-oKbdInteractiveAuthentication=yes'),
      );
      expect(
        passwordLaunch.arguments,
        contains('-oPreferredAuthentications=password,keyboard-interactive'),
      );
      expect(
        passwordLaunch.arguments,
        contains('-oNumberOfPasswordPrompts=1'),
      );
      expect(passwordLaunch.arguments, isNot(contains('-i')));
    },
  );

  test(
    'buildSshSessionEnvironment preserves user home, PATH, and SSH_AUTH_SOCK while stripping session/askpass vars',
    () {
      final windowsEnv = buildSshSessionEnvironment(
        {
          '=C:': 'C:\\',
          'SystemRoot': 'C:\\Windows',
          'ProgramData': 'C:\\ProgramData',
          'USERPROFILE': 'C:\\Users\\alice',
          'HOMEDRIVE': 'C:',
          'HOMEPATH': '\\Users\\alice',
          'Path': 'C:\\Windows\\System32;C:\\Users\\alice\\AppData\\Local\\bin',
          'SSH_AUTH_SOCK': '\\\\.\\pipe\\openssh-ssh-agent',
          'CHIYO_SESSION_TOKEN': 'secret-session-token',
          'SSH_ASKPASS': 'C:\\old\\askpass.exe',
          'SSH_ASKPASS_REQUIRE': 'force',
          'CHIYO_SSH_ASKPASS_PIPE': '\\\\.\\pipe\\chiyo-ssh-old',
        },
        isWindows: true,
        fallbackTempPath: 'C:\\Temp',
      );
      expect(windowsEnv['USERPROFILE'], 'C:\\Users\\alice');
      expect(windowsEnv['HOMEDRIVE'], 'C:');
      expect(windowsEnv['HOMEPATH'], '\\Users\\alice');
      expect(
        windowsEnv['Path'],
        'C:\\Windows\\System32;C:\\Users\\alice\\AppData\\Local\\bin',
      );
      expect(windowsEnv.containsKey('PATH'), isFalse);
      expect(windowsEnv['SSH_AUTH_SOCK'], '\\\\.\\pipe\\openssh-ssh-agent');
      expect(windowsEnv['WINDIR'], 'C:\\Windows');
      expect(windowsEnv['TEMP'], 'C:\\Temp');
      expect(windowsEnv['TMP'], 'C:\\Temp');
      expect(windowsEnv.containsKey('=C:'), isFalse);
      expect(windowsEnv.containsKey('CHIYO_SESSION_TOKEN'), isFalse);
      expect(windowsEnv.containsKey('SSH_ASKPASS'), isFalse);
      expect(windowsEnv.containsKey('SSH_ASKPASS_REQUIRE'), isFalse);
      expect(windowsEnv.containsKey('CHIYO_SSH_ASKPASS_PIPE'), isFalse);

      final posixEnv = buildSshSessionEnvironment(
        {
          'HOME': '/Users/alice',
          'PATH': '/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin',
          'SSH_AUTH_SOCK': '/private/tmp/com.apple.launchd.xxx/Listeners',
          'CHIYO_SESSION_TOKEN': 'secret-session-token',
          'SSH_ASKPASS': '/tmp/old-askpass',
          'SSH_ASKPASS_REQUIRE': 'force',
          'CHIYO_SSH_SOCKET': '/tmp/chiyo-ssh-old/askpass.sock',
        },
        isWindows: false,
        fallbackTempPath: '/tmp',
      );
      expect(posixEnv['HOME'], '/Users/alice');
      expect(
        posixEnv['PATH'],
        '/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin',
      );
      expect(
        posixEnv['SSH_AUTH_SOCK'],
        '/private/tmp/com.apple.launchd.xxx/Listeners',
      );
      expect(posixEnv['LANG'], 'C.UTF-8');
      expect(posixEnv['TMPDIR'], '/tmp');
      expect(posixEnv.containsKey('CHIYO_SESSION_TOKEN'), isFalse);
      expect(posixEnv.containsKey('SSH_ASKPASS'), isFalse);
      expect(posixEnv.containsKey('SSH_ASKPASS_REQUIRE'), isFalse);
      expect(posixEnv.containsKey('CHIYO_SSH_SOCKET'), isFalse);

      expect(
        defaultLocalKnownHostsPath(
          environment: const <String, String>{},
          isWindows: false,
          isMacOS: true,
          isLinux: false,
          posixHomeResolver: () => '/Users/testuser/',
        ),
        '/Users/testuser/.ssh/known_hosts',
      );
      expect(
        defaultLocalKnownHostsPath(
          environment: const {'HOME': '/Users/override/'},
          isWindows: false,
          isMacOS: true,
          isLinux: false,
          posixHomeResolver: () => '/Users/ignored',
        ),
        '/Users/override/.ssh/known_hosts',
      );
      expect(
        defaultLocalKnownHostsPath(
          environment: const <String, String>{},
          isWindows: false,
          isMacOS: false,
          isLinux: false,
        ),
        isNull,
      );
    },
  );

  test(
    'real OpenSSH reads ~/.ssh/config aliases, ProxyJump, and ProxyCommand while keeping Chiyo known_hosts',
    () async {
      final root = await Directory.systemTemp.createTemp('ssh config % ');
      addTearDown(() => root.delete(recursive: true));
      final userHome = await Directory('${root.path}/user home').create();
      final sshDir = await Directory('${userHome.path}/.ssh').create();
      final configFile = await File('${sshDir.path}/config').writeAsString('''
Host app-via-jump
  HostName 10.24.0.15
  ProxyJump bastion-box
  IdentityFile ~/.ssh/unapproved_personal_key
  IdentitiesOnly no

Host app-via-proxy
  HostName 10.24.0.16
  ProxyCommand cloudflared access ssh --hostname %h
''');
      final globalHosts = await File(
        '${root.path}/global known hosts',
      ).writeAsString('');
      final hosts = '${root.path}/known hosts';
      final key = '${root.path}/private key';
      final baseEnv = Map<String, String>.from(Platform.environment)
        ..removeWhere(
          (k, _) => {
            'home',
            'userprofile',
            'homedrive',
            'homepath',
          }.contains(k.toLowerCase()),
        )
        ..addAll({'HOME': userHome.path, 'USERPROFILE': userHome.path});

      final jumpLaunch = sshSessionLaunch(
        target: SshSessionTarget(
          host: 'app-via-jump',
          port: 2222,
          user: 'fixture',
          authentication: 'publickey',
          credentialUse: 'login',
          validity: 'session',
        ),
        executable: executable,
        knownHostsPath: hosts,
        globalKnownHostsPath: globalHosts.path,
        privateKeyPath: key,
        baseEnvironment: baseEnv,
        onLoginChallenge: (_) async => null,
      );
      expect(jumpLaunch.arguments, isNot(contains('-F')));
      expect(jumpLaunch.arguments[jumpLaunch.arguments.indexOf('-i') + 1], key);

      // Both Win32-OpenSSH (GetUserProfileDirectoryW) and POSIX OpenSSH
      // (getpwuid(getuid())->pw_dir) ignore HOME/USERPROFILE when locating the
      // default ~/.ssh/config. Launch arguments are verified above not to pass
      // -F; here we pass -F only to ssh -G to verify OpenSSH config merging
      // with Chiyo's flags against this synthetic config file.
      List<String> probeArgs(List<String> launchArgs) => [
        '-G',
        '-F',
        configFile.path,
        ...launchArgs,
      ];

      final jumpResult = await Process.run(
        executable,
        probeArgs(jumpLaunch.arguments),
        environment: jumpLaunch.environment,
        includeParentEnvironment: false,
      );
      expect(jumpResult.exitCode, 0, reason: '${jumpResult.stderr}');
      final jumpLines = const LineSplitter().convert(
        jumpResult.stdout as String,
      );
      String normalized(String path) =>
          Platform.isWindows ? path.replaceAll('\\', '/') : path;
      expect(jumpLines, contains('hostname 10.24.0.15'));
      expect(jumpLines, contains('port 2222'));
      expect(jumpLines, contains('proxyjump bastion-box'));
      expect(jumpLines, contains('identitiesonly yes'));
      expect(
        jumpLines,
        contains('userknownhostsfile ${normalized(hosts)}'),
      );
      expect(
        jumpLines,
        contains('globalknownhostsfile ${normalized(globalHosts.path)}'),
      );

      final proxyLaunch = sshSessionLaunch(
        target: SshSessionTarget(
          host: 'app-via-proxy',
          port: 22,
          user: 'fixture',
          authentication: 'password',
          credentialUse: 'login',
          validity: 'session',
        ),
        executable: executable,
        knownHostsPath: hosts,
        globalKnownHostsPath: globalHosts.path,
        baseEnvironment: baseEnv,
        onLoginChallenge: (_) async => null,
      );
      expect(proxyLaunch.arguments, isNot(contains('-F')));
      final proxyResult = await Process.run(
        executable,
        probeArgs(proxyLaunch.arguments),
        environment: proxyLaunch.environment,
        includeParentEnvironment: false,
      );
      expect(proxyResult.exitCode, 0, reason: '${proxyResult.stderr}');
      final proxyLines = const LineSplitter().convert(
        proxyResult.stdout as String,
      );
      expect(proxyLines, contains('hostname 10.24.0.16'));
      expect(
        proxyLines,
        contains('proxycommand cloudflared access ssh --hostname %h'),
      );
      expect(proxyLines, contains('identitiesonly no'));
    },
    skip: !File(executable).existsSync() ? 'OpenSSH is unavailable' : false,
  );
}
