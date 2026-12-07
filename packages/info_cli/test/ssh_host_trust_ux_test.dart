import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:info_cli/chiyo_cli.dart';
import 'package:info_cli/ssh_session.dart';
import 'package:info_cli/ssh_session_launch.dart';
import 'package:info_cli/ssh_session_transport.dart';
import 'package:info_core/agent_server.dart';
import 'package:info_core/info_core.dart';
import 'package:info_remote/app_endpoint.dart';
import 'package:test/test.dart';

class _DiagnosticFailTransport implements SshTransportProcess {
  _DiagnosticFailTransport(this.diagnosticText) {
    unawaited(() async {
      diag.add(utf8.encode(diagnosticText));
      await diag.close();
      await out.close();
      ended.complete(255);
    }());
  }

  final String diagnosticText;
  final out = StreamController<List<int>>();
  final diag = StreamController<List<int>>();
  final ended = Completer<int>();

  @override
  Stream<List<int>> get output => out.stream;

  @override
  Stream<List<int>> get diagnostics => diag.stream;

  @override
  Future<int> get exitCode => ended.future;

  @override
  Future<void> send(List<int> bytes) async {}

  @override
  Future<void> closeInput() async {}

  @override
  Future<void> terminate() async {
    if (!ended.isCompleted) ended.complete(255);
  }
}

void main() {
  test(
    'SshSession classifies unknown host and changed host key diagnostics cleanly',
    () async {
      final unknown = SshSession(
        id: 'ssh-unknown',
        binding: const SshSessionBinding('lib', 'dev', 'ctrl'),
        transport: _DiagnosticFailTransport(
          'No ED25519 host key is known for 203.0.113.10 and you have requested strict checking.\r\nHost key verification failed.\r\n',
        ),
        authorize: (_) async {},
      );
      await expectLater(
        unknown.ready,
        throwsA(
          isA<SshTransportFailure>().having(
            (e) => e.code,
            'code',
            'ssh_host_unknown',
          ),
        ),
      );
      expect(unknown.closeReason, 'ssh_host_unknown');

      final changed = SshSession(
        id: 'ssh-changed',
        binding: const SshSessionBinding('lib', 'dev', 'ctrl'),
        transport: _DiagnosticFailTransport(
          '@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@\r\n'
          '@    WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED!     @\r\n'
          '@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@\r\n'
          'Host key verification failed.\r\n',
        ),
        authorize: (_) async {},
      );
      await expectLater(
        changed.ready,
        throwsA(
          isA<SshTransportFailure>().having(
            (e) => e.code,
            'code',
            'ssh_host_key_changed',
          ),
        ),
      );
      expect(changed.closeReason, 'ssh_host_key_changed');
    },
  );

  test(
    'defaultLocalKnownHostsPath and readLocalKnownHostsBytes read local ~/.ssh/known_hosts read-only',
    () async {
      expect(
        defaultLocalKnownHostsPath(
          environment: {'USERPROFILE': r'C:\Users\alice'},
          isWindows: true,
        ),
        r'C:\Users\alice\.ssh\known_hosts',
      );
      expect(
        defaultLocalKnownHostsPath(
          environment: {'HOME': '/Users/alice/'},
          isWindows: false,
        ),
        '/Users/alice/.ssh/known_hosts',
      );

      final root = await Directory.systemTemp.createTemp('chiyo-local-kh-');
      addTearDown(() => root.delete(recursive: true));
      final missing = await readLocalKnownHostsBytes(
        path: '${root.path}/missing',
      );
      expect(missing, isEmpty);

      final existing = File('${root.path}/known_hosts');
      await existing.writeAsString('203.0.113.10 ssh-ed25519 AAAA\n');
      final bytes = await readLocalKnownHostsBytes(path: existing.path);
      expect(utf8.decode(bytes), '203.0.113.10 ssh-ed25519 AAAA\n');
    },
  );

  test(
    'chiyo ssh request returns clear actionable Chinese guidance when known_hosts is not configured',
    () async {
      final root = await Directory.systemTemp.createTemp('chiyo-ssh-hint-');
      addTearDown(() => root.delete(recursive: true));
      final service = InformationService(
        repository: MemoryInformationRepository(),
      );
      addTearDown(service.close);
      final appToken = '${'A' * 22}.${'B' * 43}';
      const libraryId = 'synthetic-library-t700';
      final server = await AgentServer.start(
        service.agent,
        port: 0,
        connectionToken: appToken,
        libraryId: libraryId,
        enableCredentialBatches: true,
      );
      addTearDown(server.close);

      var credential = await service.owner.createStringCredential(
        name: 'SSH 密码',
        publicPurpose: '',
        secret: 'SYNTHETIC_SECRET',
      );
      credential = await service.owner.updateCredentialMetadata(
        credential.id,
        credential.revision,
        name: credential.name,
        publicPurpose: '',
        privateNote: '',
        suggestedBinding: 'password',
        discoverable: true,
      );

      await AppEndpointStore('${root.path}/endpoint').publish(
        AppEndpoint(
          port: server.port,
          pid: pid,
          token: appToken,
          libraryId: libraryId,
        ),
      );

      final baseEnv = <String, String>{
        'CHIYO_CONNECTION_DIRECTORY': '${root.path}/endpoint',
        'CHIYO_STATE_DIR': '${root.path}/state',
      };
      final started = await ChiyoCli(environment: baseEnv).run([
        'chat',
        'start',
        '--agent',
        'Test',
        '--id',
        't7-chat',
        '--label',
        'T7',
        '--json',
      ]);
      expect(started.exitCode, 0, reason: started.render());
      final sessionToken =
          (started.output['data'] as Map)['sessionToken'] as String;

      final denied = await ChiyoCli(
        environment: {...baseEnv, 'CHIYO_SESSION_TOKEN': sessionToken},
      ).run([
        'ssh',
        'request',
        '--credential',
        credential.id,
        '--host',
        '203.0.113.10',
        '--port',
        '22',
        '--user',
        'deploy',
        '--auth',
        'password',
        '--purpose',
        'T7 测试',
        '--json',
      ]);
      expect(denied.exitCode, 3);
      final error = denied.output['error'] as Map;
      expect(error['code'], 'receiver_not_ready');
      expect(error['message'], contains('受信任的 SSH 主机公钥清单'));
      expect(error['message'], contains('同时信任本机连过的 SSH 服务器'));

      // Enabling local known_hosts fallback allows submitting the SSH request
      // even without a managed known_hosts file.
      await service.owner.setSshAllowLocalKnownHosts(true);
      final accepted = await ChiyoCli(
        environment: {...baseEnv, 'CHIYO_SESSION_TOKEN': sessionToken},
      ).run([
        'ssh',
        'request',
        '--credential',
        credential.id,
        '--host',
        '203.0.113.10',
        '--port',
        '22',
        '--user',
        'deploy',
        '--auth',
        'password',
        '--purpose',
        'T7 测试',
        '--json',
      ]);
      expect(accepted.exitCode, 0, reason: accepted.render());
    },
  );
}
