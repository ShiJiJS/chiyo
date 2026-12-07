import 'dart:convert';
import 'dart:io';

import 'package:info_cli/agent_client.dart';
import 'package:info_core/info_core.dart';
import 'package:test/test.dart';

import 'support/runtime_harness.dart';

void main() {
  test(
    'buildCredentialTargetEnvironment preserves standard Windows runtime env and strips Chiyo internal vars',
    () {
      final env = buildCredentialTargetEnvironment(
        baseEnvironment: {
          '=C:': r'C:\',
          '': 'empty-key',
          'BAD\u0000KEY': 'bad',
          'BAD_VAL': 'val\u0000x',
          'SystemRoot': r'C:\Windows',
          'WINDIR': r'C:\Windows',
          'PATH': r'C:\Users\alice\bin;C:\Windows\System32',
          'Path': r'C:\duplicate-lower-case-ignored',
          'USERPROFILE': r'C:\Users\alice',
          'HOME': r'C:\Users\alice',
          'APPDATA': r'C:\Users\alice\AppData\Roaming',
          'LOCALAPPDATA': r'C:\Users\alice\AppData\Local',
          'HTTP_PROXY': 'http://127.0.0.1:7890',
          'HTTPS_PROXY': 'http://127.0.0.1:7890',
          'NO_PROXY': 'localhost,127.0.0.1',
          'ALL_PROXY': 'socks5://127.0.0.1:7891',
          'CHIYO_SESSION_TOKEN': 'secret-session',
          'chiyo_state_dir': r'C:\secret\state',
          'CHIYO_CONNECTION_DIRECTORY': r'C:\secret\conn',
          'INFO_SESSION_SECRET': 'secret-info',
          'info_debug': '1',
          'AGENT_INFO_TOKEN': 'secret-agent',
          'agent_info_home': r'C:\secret\agent',
          'TEMP': r'C:\Users\alice\Temp',
          'TMP': r'C:\Users\alice\Temp',
        },
        isWindows: true,
        fallbackTempPath: r'C:\FallbackTemp',
      );

      expect(env['PATH'], r'C:\Users\alice\bin;C:\Windows\System32');
      expect(env.containsKey('Path'), isFalse);
      expect(env['USERPROFILE'], r'C:\Users\alice');
      expect(env['HOME'], r'C:\Users\alice');
      expect(env['APPDATA'], r'C:\Users\alice\AppData\Roaming');
      expect(env['LOCALAPPDATA'], r'C:\Users\alice\AppData\Local');
      expect(env['HTTP_PROXY'], 'http://127.0.0.1:7890');
      expect(env['HTTPS_PROXY'], 'http://127.0.0.1:7890');
      expect(env['NO_PROXY'], 'localhost,127.0.0.1');
      expect(env['ALL_PROXY'], 'socks5://127.0.0.1:7891');
      expect(env['TEMP'], r'C:\Users\alice\Temp');
      expect(env['TMP'], r'C:\Users\alice\Temp');

      for (final stripped in [
        'CHIYO_SESSION_TOKEN',
        'chiyo_state_dir',
        'CHIYO_CONNECTION_DIRECTORY',
        'INFO_SESSION_SECRET',
        'info_debug',
        'AGENT_INFO_TOKEN',
        'agent_info_home',
        '=C:',
        '',
        'BAD\u0000KEY',
        'BAD_VAL',
      ]) {
        expect(env.containsKey(stripped), isFalse, reason: stripped);
      }

      // Fallback fills missing Windows essentials without overriding user values.
      final fallback = buildCredentialTargetEnvironment(
        baseEnvironment: {'SystemRoot': r'C:\Windows'},
        isWindows: true,
        fallbackTempPath: r'C:\FallbackTemp',
      );
      expect(fallback['SystemRoot'], r'C:\Windows');
      expect(fallback['WINDIR'], r'C:\Windows');
      expect(fallback['PATH'], r'C:\Windows\System32');
      expect(fallback['TEMP'], r'C:\FallbackTemp');
      expect(fallback['TMP'], r'C:\FallbackTemp');
    },
  );

  test(
    'buildCredentialTargetEnvironment preserves standard POSIX runtime env and strips Chiyo internal vars',
    () {
      final env = buildCredentialTargetEnvironment(
        baseEnvironment: {
          'PATH': '/opt/homebrew/bin:/usr/bin:/bin',
          'HOME': '/Users/alice',
          'XDG_CONFIG_HOME': '/Users/alice/.config',
          'HTTP_PROXY': 'http://127.0.0.1:7890',
          'HTTPS_PROXY': 'http://127.0.0.1:7890',
          'NO_PROXY': 'localhost,127.0.0.1',
          'ALL_PROXY': 'socks5://127.0.0.1:7891',
          'TMPDIR': '/Users/alice/tmp',
          'CHIYO_SESSION_TOKEN': 'secret-session',
          'chiyo_connection_directory': '/tmp/chiyo',
          'INFO_SESSION_SECRET': 'secret-info',
          'AGENT_INFO_DIR': '/tmp/agent-info',
        },
        isWindows: false,
        fallbackTempPath: '/tmp/fallback',
      );

      expect(env['PATH'], '/opt/homebrew/bin:/usr/bin:/bin');
      expect(env['HOME'], '/Users/alice');
      expect(env['XDG_CONFIG_HOME'], '/Users/alice/.config');
      expect(env['HTTP_PROXY'], 'http://127.0.0.1:7890');
      expect(env['HTTPS_PROXY'], 'http://127.0.0.1:7890');
      expect(env['NO_PROXY'], 'localhost,127.0.0.1');
      expect(env['ALL_PROXY'], 'socks5://127.0.0.1:7891');
      expect(env['TMPDIR'], '/Users/alice/tmp');
      expect(env.keys.any((k) => k.toLowerCase().startsWith('chiyo_')), isFalse);
      expect(env.keys.any((k) => k.toLowerCase().startsWith('info_')), isFalse);
      expect(
        env.keys.any((k) => k.toLowerCase().startsWith('agent_info_')),
        isFalse,
      );

      final fallback = buildCredentialTargetEnvironment(
        baseEnvironment: {},
        isWindows: false,
        fallbackTempPath: '/tmp/fallback',
      );
      expect(fallback['PATH'], '/usr/bin:/bin:/usr/sbin:/sbin');
      expect(fallback['TMPDIR'], '/tmp/fallback');
    },
  );

  test(
    'real runtime worker passes standard system env and approved overrides while keeping worker isolated',
    () async {
      final root = await Directory.systemTemp.createTemp('chiyo-env-e2e-');
      addTearDown(() => root.delete(recursive: true));
      final probe = File('${root.path}/env_probe.dart');
      await probe.writeAsString('''
import 'dart:convert';
import 'dart:io';

void main() {
  final env = Platform.environment;
  final pathEntries = env.entries.where((e) => e.key.toLowerCase() == 'path').toList();
  stdout.writeln(jsonEncode({
    'hasPath': pathEntries.isNotEmpty && pathEntries.first.value.isNotEmpty,
    'pathCount': pathEntries.length,
    'home': Platform.isWindows ? env['USERPROFILE'] : env['HOME'],
    'approvedSecret': env['SYNTHETIC_SECRET'] == 'synthetic-token',
    'approvedOverride': env['CUSTOM_OVERRIDE'] == 'approved-value',
    'noChiyoInternal': env.keys.every((k) {
      final lower = k.toLowerCase();
      return !lower.startsWith('chiyo_') &&
          !lower.startsWith('info_') &&
          !lower.startsWith('agent_info_');
    }),
  }));
}
''');

      final h = await RuntimeHarness.create(
        inspectTool: true,
        enableReusableCredentialUse: true,
      );
      addTearDown(h.close);

      final launch = <String, dynamic>{
        'receiver': 'program_env',
        'executable': h.executablePath,
        'argv': [probe.path],
        'cwd': root.path,
        'env': {
          'SYNTHETIC_SECRET': {'secret': 'token'},
          'CUSTOM_OVERRIDE': 'approved-value',
        },
      };
      final request = await h.client.execute({
        'protocolVersion': 2,
        'command': 'request-use',
        'purpose': 'Verify target environment inheritance',
        'credentials': [
          {
            'alias': 'token',
            'credentialId': h.credential.id,
            'version': h.credential.version,
          },
        ],
        'launch': launch,
      });
      expect(request['status'], 'pending', reason: '$request');
      await h.service.owner.decideCredentialUse(
        request['requestId'] as String,
        approveCredential: true,
      );
      final accepted = await h.client.execute({
        'protocolVersion': 2,
        'command': 'run-use',
        'requestId': request['requestId'],
        'operationId': 'env-check',
        'launch': launch,
      });
      expect(accepted['status'], 'accepted', reason: '$accepted');
      await h.client.drainCredentialExecutions();

      final status = await h.client.execute({
        'protocolVersion': 2,
        'command': 'execution-status',
        'executionId': accepted['executionId'],
      });
      expect(status['executionState'], 'exited', reason: '$status');
      expect(status['exitCode'], 0, reason: '$status');

      final output = await h.client.execute({
        'protocolVersion': 2,
        'command': 'execution-output',
        'executionId': accepted['executionId'],
      });
      final stdoutText = utf8.decode(
        (output['chunks'] as List)
            .where((c) => c['stream'] == 'stdout')
            .expand<int>((c) => base64Decode(c['dataBase64'] as String))
            .toList(),
      );
      final report = jsonDecode(stdoutText) as Map<String, dynamic>;
      expect(report['hasPath'], isTrue);
      expect(report['pathCount'], 1);
      final expectedHome = Platform.isWindows
          ? Platform.environment['USERPROFILE']
          : Platform.environment['HOME'];
      expect(report['home'], expectedHome);
      expect(report['approvedSecret'], isTrue);
      expect(report['approvedOverride'], isTrue);
      expect(report['noChiyoInternal'], isTrue);
    },
    skip: !Platform.isWindows && !Platform.isMacOS,
  );
}
