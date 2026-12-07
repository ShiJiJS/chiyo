import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:info_cli/agent_client.dart';
import 'package:info_core/info_core.dart';
import 'package:test/test.dart';
import 'support/runtime_harness.dart';

void main() {
  test(
    'real client runs only the approved plan and strips parent tokens before child launch',
    () async {
      final folder = await Directory.systemTemp.createTemp(
        'runtime-json-tree-',
      );
      final release = File('${folder.path}/release');
      final ready = File('${folder.path}/ready');
      await File('${folder.path}/api').writeAsString('''
import 'dart:convert';
import 'dart:io';
Future<void> main() async {
  stdout.writeln(jsonEncode({'tokenMatches': Platform.environment['GH_TOKEN'] == 'synthetic-token',
    'parentTokenAbsent': !Platform.environment.containsKey('GITHUB_TOKEN')}));
  await stdout.flush();
  await Process.start(Platform.resolvedExecutable, ['descendant.dart'], mode: ProcessStartMode.detached);
  exit(7);
}
''');
      await File('${folder.path}/descendant.dart').writeAsString('''
import 'dart:io';
Future<void> main() async {
  await File('ready').writeAsString('ready');
  final end = DateTime.now().add(const Duration(seconds: 15));
  while (!await File('release').exists()) {
    if (DateTime.now().isAfter(end)) exit(70);
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}
''');
      final h = await RuntimeHarness.create();
      final client = AgentClient(h.server.port);
      addTearDown(() async {
        await release.writeAsString('release');
        await client.drainCredentialExecutions().timeout(
          const Duration(seconds: 15),
        );
        client.close();
        await h.close();
        await folder.delete(recursive: true);
      });
      Future<Map<String, dynamic>> command(Map<String, Object?> data) =>
          client.execute(Map<String, dynamic>.from(data));

      expect(
        (await command({
          'command': 'session',
          'chatLabel': 'Real CLI tree',
          'externalChatId': 'synthetic-runtime-cli',
        }))['status'],
        'ok',
      );
      final launch = {
        'receiver': 'program_env',
        'executable': Platform.resolvedExecutable,
        'argv': ['api', 'user'],
        'cwd': folder.path,
        'env': {
          'GH_TOKEN': {'secret': 'token'},
        },
      };
      Future<String> request() async {
        final result = await command({
          'protocolVersion': 2,
          'command': 'request-use',
          'purpose': 'Real CLI controlled launch',
          'credentials': [
            {'alias': 'token', 'credentialId': h.credential.id, 'version': 1},
          ],
          'launch': launch,
        });
        expect(result['status'], 'pending', reason: jsonEncode(result));
        final id = result['requestId'] as String;
        await h.service.owner.decideCredentialUse(id, approveCredential: true);
        return id;
      }

      final used = await request();
      final unused = await request();
      final modified = await command({
        'protocolVersion': 2,
        'command': 'run-use',
        'requestId': used,
        'operationId': 'tree-op',
        'launch': {
          ...launch,
          'env': {
            'OTHER_TOKEN': {'secret': 'token'},
          },
        },
      });
      expect(modified['errorCode'], 'scope_not_approved');
      expect(h.service.owner.credentialExecutions, isEmpty);
      final accepted = await command({
        'protocolVersion': 2,
        'command': 'run-use',
        'requestId': used,
        'operationId': 'tree-op',
        'launch': launch,
      });
      expect(accepted['status'], 'accepted');
      final deadline = DateTime.now().add(const Duration(seconds: 10));
      while (!await ready.exists()) {
        if (DateTime.now().isAfter(deadline)) {
          fail('Real CLI descendant did not start');
        }
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      final replay = await command({
        'protocolVersion': 2,
        'command': 'run-use',
        'requestId': used,
        'operationId': 'tree-op',
        'launch': launch,
      });
      expect(replay['duplicate'], isTrue);
      expect(replay['executionId'], accepted['executionId']);
      final output = await command({
        'command': 'execution-output',
        'executionId': accepted['executionId'],
      });
      final raw = <int>[
        for (final dynamic chunk in output['chunks'] as List)
          ...base64Decode(chunk['dataBase64'] as String),
      ];
      expect(jsonDecode(utf8.decode(raw)), {
        'tokenMatches': true,
        'parentTokenAbsent': true,
      });
      var drainDone = false;
      final drainFuture = client.drainCredentialExecutions().then(
        (_) => drainDone = true,
      );
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(drainDone, isFalse);
      await release.writeAsString('release');
      await drainFuture.timeout(const Duration(seconds: 10));
      client.close();
      final execution = h.service.owner.credentialExecutions.single;
      expect(execution.state, 'exited');
      expect(execution.exitCode, 7);
      expect(
        h.service.owner.credentialGrantState(
          h.service.owner.credentialUseRequests.singleWhere(
            (r) => r.id == unused,
          ),
        ),
        'available',
      );
    },
    skip: !Platform.isWindows,
  );
}
