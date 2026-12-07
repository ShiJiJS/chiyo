@TestOn('windows')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:info_cli/ssh_session.dart';
import 'package:info_cli/ssh_session_launch.dart';
import 'package:info_cli/ssh_session_windows.dart';
import 'package:info_core/info_core.dart';
import 'package:test/test.dart';

/// Actual Windows OpenSSH (-tt) -> disposable Linux SSH -> native PTY shell.
/// Zero remote Python helper is injected.
void main() {
  final fixture = Platform.environment['D7_WINDOWS_SSH_REMOTE_FIXTURE'];
  final portText = Platform.environment['D7_WINDOWS_SSH_REMOTE_PORT'];
  if (fixture == null || portText == null) {
    test(
      'Windows SSH native PTY and sudo -S -p acceptance',
      () {},
      skip:
          'Requires the disposable ssh-session-fixture container and explicit D7_WINDOWS_SSH_REMOTE_FIXTURE/PORT',
    );
    return;
  }
  final port = int.parse(portText);
  final root = Directory.current.parent.parent.absolute.path;
  final helper =
      Platform.environment['D7_WINDOWS_SSH_HELPER'] ??
      '$root/build/ssh-session/native/Release/info-ssh-session.exe';
  final ssh = '${Platform.environment['SystemRoot']}\\System32\\OpenSSH\\ssh.exe';

  Future<SshSession> connect({bool password = false}) async {
    final emptyGlobal = File('$fixture/global_known_hosts');
    if (!await emptyGlobal.exists()) await emptyGlobal.writeAsString('');
    final launch = sshSessionLaunch(
      target: SshSessionTarget(
        host: '127.0.0.1',
        port: port,
        user: 'fixture',
        authentication: password ? 'password' : 'publickey',
        credentialUse: 'login',
        validity: 'session',
      ),
      executable: ssh,
      knownHostsPath: '$fixture/known_hosts',
      globalKnownHostsPath: emptyGlobal.path,
      privateKeyPath: password ? null : '$fixture/client',
      onLoginChallenge: (_) async =>
          password ? utf8.encode('synthetic-login-only') : null,
    );
    final transport = await WindowsSshTransportLauncher(
      helperPath: helper,
    ).start(launch);
    final session = SshSession(
      id: 'win-remote-${DateTime.now().microsecondsSinceEpoch}',
      binding: const SshSessionBinding('lib', 'dev', 'chat'),
      transport: transport,
      authorize: (_) async {},
      secrets: [if (password) utf8.encode('synthetic-login-only')],
    );
    try {
      await session.ready.timeout(const Duration(seconds: 20));
      expect(session.capabilities['pty'], isTrue);
      expect(session.capabilities['remoteHelper'], isFalse);
      return session;
    } catch (_) {
      await session.close(force: true);
      rethrow;
    }
  }

  Future<Map<String, dynamic>> waitExited(SshSession session, String runId) async {
    final deadline = DateTime.now().add(const Duration(seconds: 15));
    while (DateTime.now().isBefore(deadline)) {
      final run = session.status(runId: runId)['run'] as Map?;
      if (run?['state'] == 'exited') {
        return Map<String, dynamic>.from(run!);
      }
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    throw StateError('Run $runId timed out');
  }

  String outputOf(SshSession session, String runId) =>
      (session.output(runId: runId)['output'] as List)
          .map((e) => (e as Map)['text'] as String)
          .join();

  test(
    'Windows native PTY retains one shell, supports interactive input, and handles Ctrl+C',
    () async {
      final session = await connect();
      try {
        expect(
          (await session.run(
            'r1',
            'cd /tmp; export CHIYO_WINDOWS_PROOF=retained',
          ))['status'],
          'accepted',
        );
        expect((await waitExited(session, 'r1'))['exitCode'], 0);

        expect(
          (await session.run(
            'r2',
            'printf "%s:%s\\n" "\$PWD" "\$CHIYO_WINDOWS_PROOF"',
          ))['status'],
          'accepted',
        );
        expect((await waitExited(session, 'r2'))['exitCode'], 0);
        expect(outputOf(session, 'r2'), contains('/tmp:retained'));

        expect(
          (await session.run(
            'r3',
            'printf "confirm?"; read -r ans; printf "answer:%s\\n" "\$ans"',
          ))['status'],
          'accepted',
        );
        await Future<void>.delayed(const Duration(milliseconds: 200));
        expect(outputOf(session, 'r3'), contains('confirm?'));
        expect(
          (await session.input('r3', 'in1', utf8.encode('y\n')))['status'],
          'accepted',
        );
        expect((await waitExited(session, 'r3'))['exitCode'], 0);
        expect(outputOf(session, 'r3'), contains('answer:y'));

        expect(
          (await session.run('r4', 'sleep 30'))['status'],
          'accepted',
        );
        await Future<void>.delayed(const Duration(milliseconds: 200));
        expect((await session.interrupt('r4'))['status'], 'accepted');
        expect((await waitExited(session, 'r4'))['exitCode'], 130);
      } finally {
        await session.close(force: true);
      }
    },
  );

  test(
    'Windows password login and real sudo -S -p succeed without leaking secrets',
    () async {
      final session = await connect(password: true);
      try {
        expect(
          (await session.run(
            'sudo1',
            'sudo -k /usr/bin/id -u',
            sudoSecret: utf8.encode('synthetic-sudo-only'),
          ))['status'],
          'accepted',
        );
        expect((await waitExited(session, 'sudo1'))['exitCode'], 0);
        final out = outputOf(session, 'sudo1');
        expect(out, contains('0'));
        expect(out, isNot(contains('synthetic-login-only')));
        expect(out, isNot(contains('synthetic-sudo-only')));
        expect(out, isNot(contains('__CHIYO_SUDO_')));
      } finally {
        await session.close(force: true);
      }
    },
  );
}
