@TestOn('windows || mac-os')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:info_cli/device_credential_host.dart';
import 'package:info_cli/private_device_state.dart';
import 'package:info_cli/ssh_session.dart';
import 'package:info_cli/ssh_session_launch.dart';
import 'package:info_cli/ssh_session_macos.dart';
import 'package:info_cli/ssh_session_transport.dart';
import 'package:info_cli/ssh_session_windows.dart';
import 'package:info_core/agent_server.dart';
import 'package:info_core/info_core.dart';
import 'package:info_remote/agent_connection.dart';
import 'package:info_remote/app_endpoint.dart';
import 'package:test/test.dart';

void main() {
  final root = Directory.current.parent.parent.absolute.path;
  final helper =
      Platform.environment['CHIYO_SSH_TEST_HELPER'] ??
      (Platform.isWindows
          ? '$root/build/ssh-session/native/Release/info-ssh-session.exe'
          : null);
  final python =
      Platform.environment['CHIYO_SSH_AUTH_TEST_PYTHON'] ??
      (Platform.isWindows
          ? '$root/build/ssh-session/qa-venv/Scripts/python.exe'
          : null);
  final available =
      helper != null &&
      python != null &&
      File(helper).existsSync() &&
      File(python).existsSync();

  Future<({int code, String output, String diagnostics, int challenges, String attempts})>
  runFixture({
    required String mode,
    List<int>? passwordBytes = const [
      115,
      121,
      110,
      116,
      104,
      101,
      116,
      105,
      99,
      45,
      108,
      111,
      103,
      105,
      110,
      45,
      112,
      97,
      115,
      115,
      119,
      111,
      114,
      100,
    ],
    bool untrustedHost = false,
  }) async {
    final temp = await Directory.systemTemp.createTemp('ssh-auth-');
    addTearDown(() => temp.delete(recursive: true));
    final fixture = await Process.start(python!, [
      '../../scripts/qa/ssh-session-fixture/keyboard_interactive.py',
      temp.path,
      '--mode',
      mode,
    ]);
    unawaited(fixture.stderr.drain<void>());
    addTearDown(() async {
      await fixture.stdin.close();
      expect(await fixture.exitCode.timeout(const Duration(seconds: 5)), 0);
    });
    final facts =
        jsonDecode(
              await fixture.stdout
                  .transform(utf8.decoder)
                  .transform(const LineSplitter())
                  .first
                  .timeout(const Duration(seconds: 10)),
            )
            as Map<String, dynamic>;
    final empty = await File('${temp.path}/empty').writeAsString('');
    final knownHosts = untrustedHost
        ? empty.path
        : facts['knownHosts'] as String;
    final launcher = Platform.isWindows
        ? WindowsSshTransportLauncher(helperPath: helper!)
        : MacOsSshTransportLauncher(helperPath: helper!);
    var challenges = 0;
    final launch = sshSessionLaunch(
      target: SshSessionTarget(
        host: '127.0.0.1',
        port: facts['port'] as int,
        user: 'fixture',
        authentication: 'password',
        credentialUse: 'login',
        validity: 'session',
      ),
      executable: Platform.isWindows
          ? '${Platform.environment['SystemRoot']}\\System32\\OpenSSH\\ssh.exe'
          : '/usr/bin/ssh',
      knownHostsPath: knownHosts,
      globalKnownHostsPath: empty.path,
      onLoginChallenge: (_) async {
        challenges++;
        return passwordBytes;
      },
    );
    final transport = await launcher.start(launch);
    addTearDown(transport.terminate);
    final output = transport.output.transform(utf8.decoder).join();
    final diagnostics = transport.diagnostics.transform(utf8.decoder).join();
    final code = await transport.exitCode.timeout(const Duration(seconds: 10));
    final attempts = await File('${temp.path}/attempts.json').readAsString();
    return (
      code: code,
      output: await output,
      diagnostics: await diagnostics,
      challenges: challenges,
      attempts: attempts,
    );
  }

  test(
    'keyboard-interactive password prompt succeeds in a single challenge',
    () async {
      final result = await runFixture(mode: 'single-password');
      expect(result.code, 0, reason: result.diagnostics);
      expect(result.output, 'KBD_INTERACTIVE_OK\n');
      expect(result.challenges, 1);
      expect(result.attempts, '1');
      expect(
        '${result.output}${result.diagnostics}',
        isNot(contains('synthetic-login-password')),
      );
    },
    skip: !available
        ? 'Requires an explicitly built native helper and isolated Paramiko.'
        : false,
  );

  test(
    'keyboard-interactive wrong password is attempted once and never replayed',
    () async {
      final result = await runFixture(
        mode: 'single-password',
        passwordBytes: utf8.encode('synthetic-wrong-password'),
      );
      expect(result.code, 255);
      expect(result.challenges, 1);
      expect(result.attempts, '1');
      expect(
        '${result.output}${result.diagnostics}',
        isNot(contains('synthetic-wrong-password')),
      );
    },
    skip: !available
        ? 'Requires an explicitly built native helper and isolated Paramiko.'
        : false,
  );

  test(
    'keyboard-interactive rejects second-round MFA or repeated password prompts',
    () async {
      final mfa = await runFixture(mode: 'mfa-second-round');
      expect(mfa.code, 255);
      expect(mfa.challenges, 1);
      expect(mfa.diagnostics, contains('ssh_login_challenge_unsupported'));
      expect(
        '${mfa.output}${mfa.diagnostics}',
        isNot(contains('synthetic-login-password')),
      );

      final repeat = await runFixture(mode: 'repeat-password');
      expect(repeat.code, 255);
      expect(repeat.challenges, 1);
      expect(repeat.diagnostics, contains('ssh_login_challenge_repeated'));
      expect(
        '${repeat.output}${repeat.diagnostics}',
        isNot(contains('synthetic-login-password')),
      );
    },
    skip: !available
        ? 'Requires an explicitly built native helper and isolated Paramiko.'
        : false,
  );

  test(
    'keyboard-interactive rejects verification code, new password, and passphrase prompts immediately',
    () async {
      for (final mode in ['verification-first', 'new-password', 'passphrase']) {
        final result = await runFixture(mode: mode);
        expect(result.code, 255, reason: mode);
        expect(result.challenges, 0, reason: mode);
        expect(
          result.diagnostics,
          contains('ssh_login_challenge_unsupported'),
          reason: mode,
        );
        expect(
          '${result.output}${result.diagnostics}',
          isNot(contains('synthetic-login-password')),
          reason: mode,
        );
      }
    },
    skip: !available
        ? 'Requires an explicitly built native helper and isolated Paramiko.'
        : false,
  );

  test(
    'strict host verification blocks untrusted host before keyboard-interactive ASKPASS',
    () async {
      final result = await runFixture(
        mode: 'single-password',
        untrustedHost: true,
      );
      expect(result.code, 255);
      expect(result.challenges, 0);
      expect(result.diagnostics, contains('Host key verification failed'));
    },
    skip: !available
        ? 'Requires an explicitly built native helper and isolated Paramiko.'
        : false,
  );

  test(
    'SshSession surfaces login challenge guard errors instead of generic capability failure',
    () async {
      for (final code in [
        'ssh_login_challenge_unsupported',
        'ssh_login_challenge_repeated',
      ]) {
        final transport = _FailingTransport(code);
        final session = SshSession(
          id: 'ssh-guard',
          binding: const SshSessionBinding('l', 'd', 's'),
          transport: transport,
          authorize: (_) async {},
        );
        transport.fail();
        await expectLater(
          session.ready,
          throwsA(
            isA<SshTransportFailure>().having((e) => e.code, 'code', code),
          ),
        );
        expect(session.closeReason, code);
      }
    },
  );

  test(
    'ChiyoCli end-to-end ssh open/run/close over keyboard-interactive and 2FA/repeat rejection',
    () async {
      final bundleDir = await Directory.systemTemp.createTemp(
        'chiyo-kbd-cli-bundle-',
      );
      addTearDown(() async {
        for (var i = 0; i < 15; i++) {
          try {
            if (await bundleDir.exists()) {
              await bundleDir.delete(recursive: true);
            }
            break;
          } on Object {
            await Future<void>.delayed(const Duration(milliseconds: 100));
          }
        }
      });
      final helperName = Platform.isWindows
          ? 'info-ssh-session.exe'
          : 'info-ssh-session';
      final workerName = Platform.isWindows
          ? 'info-runtime-worker.exe'
          : 'info-runtime-worker';
      final cliName = Platform.isWindows ? 'chiyo.exe' : 'chiyo';
      await File(helper!).copy('${bundleDir.path}/$helperName');
      final workerPath = '${bundleDir.path}/$workerName';
      final cliPath = '${bundleDir.path}/$cliName';
      final dartBin = Platform.isWindows
          ? '$root/.tools/flutter/bin/dart.bat'
          : Platform.resolvedExecutable;
      final compileWorker = await Process.run(dartBin, [
        'compile',
        'exe',
        'bin/runtime_worker.dart',
        '-o',
        workerPath,
      ]);
      expect(compileWorker.exitCode, 0, reason: '${compileWorker.stderr}');
      final compileCli = await Process.run(dartBin, [
        'compile',
        'exe',
        'bin/chiyo.dart',
        '-o',
        cliPath,
      ]);
      expect(compileCli.exitCode, 0, reason: '${compileCli.stderr}');

      Future<void> verifyCliMode(String mode) async {
        final temp = await Directory.systemTemp.createTemp('chiyo-kbd-e2e-');
        final fixture = await Process.start(python!, [
          '../../scripts/qa/ssh-session-fixture/keyboard_interactive.py',
          temp.path,
          '--mode',
          mode,
        ]);
        unawaited(fixture.stderr.drain<void>());
        final facts =
            jsonDecode(
                  await fixture.stdout
                      .transform(utf8.decoder)
                      .transform(const LineSplitter())
                      .first
                      .timeout(const Duration(seconds: 10)),
                )
                as Map<String, dynamic>;

        const token =
            'AAAAAAAAAAAAAAAAAAAAAA.BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB';
        const libraryId = 'kbd-e2e-library-0001';
        final service = InformationService(
          repository: MemoryInformationRepository(),
        );
        final server = await AgentServer.start(
          service.agent,
          port: 0,
          enableCredentialBatches: true,
          connectionToken: token,
          libraryId: libraryId,
        );
        final profile = AgentConnectionProfile.local(
          port: server.port,
          deviceToken: token,
          libraryId: libraryId,
        );
        final endpointDir = '${temp.path}/endpoint';
        final stateDir = '${temp.path}/state';
        await AppEndpointStore(endpointDir).publish(
          AppEndpoint(
            port: server.port,
            pid: pid,
            token: token,
            libraryId: libraryId,
          ),
        );
        late String sessionToken;

        addTearDown(() async {
          final host = DeviceCredentialHost(
            profile,
            Directory('$stateDir/device-files'),
            workerExecutable: workerPath,
          );
          final journals = Directory('$stateDir/ssh-sessions');
          if (await journals.exists()) {
            await for (final file in journals.list()) {
              if (file is! File || !file.path.endsWith('.json')) continue;
              final record = await readPrivateDeviceState(file);
              if (record?['sessionId'] is String) {
                await host.execute(sessionToken, {
                  'command': 'ssh-close',
                  'sessionId': record!['sessionId'],
                  'force': true,
                });
              }
            }
          }
          await host.stopIfIdle();
          await server.close();
          await service.close();
          await fixture.stdin.close();
          await fixture.exitCode.timeout(const Duration(seconds: 5));
          for (var i = 0; i < 15; i++) {
            try {
              if (await temp.exists()) await temp.delete(recursive: true);
              break;
            } on Object {
              await Future<void>.delayed(const Duration(milliseconds: 100));
            }
          }
        });

        await service.owner.configureSshKnownHosts(
          'KbdInteractive Fixture',
          await File(facts['knownHosts'] as String).readAsBytes(),
        );
        final rawCred = await service.owner.createStringCredential(
          name: 'KbdInteractive Password',
          publicPurpose: 'E2E',
          secret: 'synthetic-login-password',
        );
        final cred = await service.owner.updateCredentialMetadata(
          rawCred.id,
          rawCred.revision,
          name: rawCred.name,
          publicPurpose: rawCred.publicPurpose,
          privateNote: '',
          suggestedBinding: '',
          discoverable: true,
        );

        Future<({int exitCode, Map<String, dynamic> output})> runCli(
          List<String> args, {
          bool withSession = true,
        }) async {
          final res = await Process.run(
            cliPath,
            [...args, '--json'],
            stdoutEncoding: utf8,
            stderrEncoding: utf8,
            environment: {
              if (withSession) 'CHIYO_SESSION_TOKEN': sessionToken,
              'CHIYO_CONNECTION_DIRECTORY': endpointDir,
              'CHIYO_STATE_DIR': stateDir,
            },
            includeParentEnvironment: true,
          );
          final combined = '${res.stdout}${res.stderr}';
          expect(combined, isNot(contains('synthetic-login-password')));
          return (
            exitCode: res.exitCode,
            output:
                jsonDecode(res.stdout as String) as Map<String, dynamic>,
          );
        }

        final startRes = await runCli([
          'chat',
          'start',
          '--agent',
          'T3 E2E Agent',
          '--label',
          'KbdInteractive CLI E2E ($mode)',
        ], withSession: false);
        expect(startRes.exitCode, 0, reason: jsonEncode(startRes.output));
        sessionToken =
            (startRes.output['data'] as Map)['sessionToken'] as String;

        final reqRes = await runCli([
          'ssh',
          'request',
          '--host',
          '127.0.0.1',
          '--port',
          '${facts['port']}',
          '--user',
          'fixture',
          '--auth',
          'password',
          '--credential',
          cred.id,
          '--purpose',
          'Test keyboard-interactive E2E ($mode)',
          '--operation',
          'req-$mode',
        ]);
        expect(reqRes.exitCode, 0, reason: jsonEncode(reqRes.output));
        final requestId =
            (reqRes.output['data'] as Map)['requestId'] as String;

        final batch = service.owner.credentialBatches.singleWhere(
          (r) => r.id == requestId,
        );
        await service.owner.decideCredentialBatch(
          requestId,
          operationId: 'approve-$mode',
          revision: batch.revision,
          approvedItems: batch.items.map((i) => i.id),
          lifetime: null,
        );

        final openRes = await runCli([
          'ssh',
          'open',
          '--request',
          requestId,
          '--operation',
          'open-$mode',
        ]);

        if (mode == 'session-password') {
          expect(openRes.exitCode, 0, reason: jsonEncode(openRes.output));
          final data = openRes.output['data'] as Map<String, dynamic>;
          expect(data['status'], 'ready');
          expect(
            (data['capabilities'] as Map)['keyboardInteractive'],
            isTrue,
          );
          final sessionId = data['sessionId'] as String;

          final runRes = await runCli([
            'ssh',
            'run',
            '--session',
            sessionId,
            '--operation',
            'run-$mode',
            '--command',
            'uname -a',
          ]);
          expect(runRes.exitCode, 0, reason: jsonEncode(runRes.output));

          final outRes = await runCli([
            'ssh',
            'output',
            '--session',
            sessionId,
            '--run',
            'run-$mode',
          ]);
          expect(outRes.exitCode, 0, reason: jsonEncode(outRes.output));
          expect(
            '${(outRes.output['data'] as Map)['output']}',
            contains('KBD_INTERACTIVE_SESSION_OK'),
          );

          final closeRes = await runCli([
            'ssh',
            'close',
            '--session',
            sessionId,
            '--force',
          ]);
          expect(closeRes.exitCode, 0, reason: jsonEncode(closeRes.output));
        } else if (mode == 'mfa-second-round') {
          expect(openRes.exitCode, 7, reason: jsonEncode(openRes.output));
          final error = openRes.output['error'] as Map<String, dynamic>;
          expect(error['code'], 'session_lost');
          expect(error['message'], contains('已安全拒答且未发送密码'));
          expect(
            (openRes.output['data'] as Map)['cause'],
            'ssh_login_challenge_unsupported',
          );
        } else if (mode == 'repeat-password') {
          expect(openRes.exitCode, 7, reason: jsonEncode(openRes.output));
          final error = openRes.output['error'] as Map<String, dynamic>;
          expect(error['code'], 'session_lost');
          expect(error['message'], contains('二次验证或多次交互问答'));
          expect(
            (openRes.output['data'] as Map)['cause'],
            'ssh_login_challenge_repeated',
          );
        }
      }

      await verifyCliMode('session-password');
      await verifyCliMode('mfa-second-round');
      await verifyCliMode('repeat-password');
    },
    skip: !available
        ? 'Requires an explicitly built native helper and isolated Paramiko.'
        : false,
    timeout: const Timeout(Duration(seconds: 60)),
  );
}

class _FailingTransport implements SshTransportProcess {
  _FailingTransport(this.code);
  final String code;
  final _out = StreamController<List<int>>();
  final _diag = StreamController<List<int>>();
  final _exit = Completer<int>();

  void fail() {
    _diag.add(utf8.encode('$code\n'));
    unawaited(_out.close());
    unawaited(_diag.close());
    _exit.complete(255);
  }

  @override
  Stream<List<int>> get output => _out.stream;
  @override
  Stream<List<int>> get diagnostics => _diag.stream;
  @override
  Future<int> get exitCode => _exit.future;
  @override
  Future<void> send(List<int> bytes) async {}
  @override
  Future<void> closeInput() async {}
  @override
  Future<void> terminate() async {}
}
