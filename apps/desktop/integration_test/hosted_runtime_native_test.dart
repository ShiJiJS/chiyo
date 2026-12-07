import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:info_cli/agent_client.dart';
import 'package:info_core/info_core.dart';
import 'package:info_storage/info_storage.dart';
import 'package:info_desktop/main.dart';
import 'support/isolated_desktop.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets(
    'native UI approval and history use the shipped resident worker across independent adapters, then retain running SSH materials across runtime exit and reopen',
    (tester) async {
      const worker = String.fromEnvironment('WORKER_EXECUTABLE'),
          ssh = String.fromEnvironment('SSH_EXECUTABLE'),
          keys = String.fromEnvironment('SSH_FIXTURE'),
          port = String.fromEnvironment('SSH_FIXTURE_PORT');
      for (final path in [worker, ssh, keys, port]) {
        expect(path, isNotEmpty);
      }
      final fixture = await IsolatedDesktopFixture.start(
        credentialWorkerExecutable: worker,
      );
      final service = fixture.service;
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox());
        await fixture.close();
      });
      final bootstrapClient = AgentClient(fixture.port);
      await bootstrapClient.execute({
        'command': 'session',
        'chatLabel': '核对北辰测试服务器',
      });
      final sessionSecret = bootstrapClient.sessionSecret!;
      bootstrapClient.close();
      Future<Map<String, dynamic>> command(Map<String, Object?> input) async {
        final client = AgentClient(
          fixture.port,
          sessionSecret: sessionSecret,
          hostedCredentialExecutions: true,
        );
        try {
          return await client.execute(Map<String, dynamic>.from(input));
        } finally {
          client.close();
        }
      }

      final host = (await File(
        '$keys/host.pub',
      ).readAsString()).split(' ').take(2).join(' ');
      await service.owner.configureSshKnownHosts(
        '合成localhost主机',
        utf8.encode('[127.0.0.1]:$port $host\n'),
      );
      final knownHosts = File('${fixture.root.path}/known_hosts');
      await knownHosts.writeAsString('[127.0.0.1]:$port $host\n');
      var credential = await service.owner.createFileCredential(
        name: '北辰测试 SSH 私钥',
        publicPurpose: '隔离原生验收',
        fileName: 'synthetic_ed25519',
        bytes: await File('$keys/client').readAsBytes(),
      );
      credential = await service.owner.updateCredentialMetadata(
        credential.id,
        credential.revision,
        name: credential.name,
        publicPurpose: credential.publicPurpose,
        privateNote: '',
        suggestedBinding: 'ssh_key',
        discoverable: true,
      );
      final item = service.owner.information.single,
          field = FieldRef(
            service.owner.information.single.id,
            service.owner.information.single.fields.first.id,
          );
      expect(item.fields.first.value, 'native.example.invalid');
      Map<String, Object?> launchPlan(List<String> remote) => {
        'receiver': 'program_file',
        'executable': ssh,
        'argv': [
          '-T',
          '-F',
          Platform.isWindows ? 'NUL' : '/dev/null',
          '-o',
          'BatchMode=yes',
          '-o',
          'StrictHostKeyChecking=yes',
          '-o',
          'UserKnownHostsFile=${knownHosts.path}',
          '-i',
          {'file': 'ssh_key'},
          '-p',
          port,
          'fixture@127.0.0.1',
          ...remote,
        ],
        'cwd': fixture.root.path,
        'env': <String, Object?>{},
      };
      Future<String> approve(String purpose, List<String> remote) async {
        final requested = await command({
          'protocolVersion': 2,
          'command': 'request-use',
          'purpose': purpose,
          'credentials': [
            {'alias': 'ssh_key', 'credentialId': credential.id, 'version': 1},
          ],
          'launch': launchPlan(remote),
          'readFields': [field.toJson()],
        });
        expect(requested['status'], 'pending');
        await tester.pumpWidget(
          InformationApp(
            key: UniqueKey(),
            service: service,
            port: fixture.port,
            runtime: fixture.bootstrap.runtime,
          ),
        );
        await tester.pumpAndSettle();
        final button = find.byKey(const ValueKey('credential-use-approve'));
        await tester.ensureVisible(button);
        await tester.tap(button);
        await tester.pumpAndSettle();
        await tester.tap(find.text('确认批准'));
        await tester.pumpAndSettle();
        final id = requested['requestId'] as String;
        expect(
          (await command({
            'command': 'read',
            'requestId': id,
            ...field.toJson(),
          }))['value'],
          'native.example.invalid',
        );
        return id;
      }

      const shortRuns = int.fromEnvironment(
        'HOSTED_SHORT_RUNS',
        defaultValue: 10,
      );
      expect(shortRuns, inInclusiveRange(10, 60));
      for (var repetition = 0; repetition < shortRuns; repetition++) {
        final repeatedRemote = [
          '/usr/bin/printf',
          '%s',
          'hosted-native-repeat',
        ];
        final repeated = await approve('重复核对合成服务器 $repetition', repeatedRemote);
        final accepted = await command({
          'protocolVersion': 2,
          'command': 'run-use',
          'requestId': repeated,
          'operationId': 'hosted-repeat-$repetition',
          'launch': launchPlan(repeatedRemote),
        });
        expect(accepted['status'], 'accepted');
        final id = accepted['executionId'] as String;
        final deadline = DateTime.now().add(const Duration(seconds: 20));
        while (true) {
          final status = await command({
            'command': 'execution-status',
            'executionId': id,
          });
          if (status['executionState'] == 'exited' &&
              status['cleanupState'] == 'complete') {
            expect(status['exitCode'], 0);
            break;
          }
          if (status['executionState'] == 'unknown' ||
              !DateTime.now().isBefore(deadline)) {
            final output = await command({
              'command': 'execution-output',
              'executionId': id,
              'cursor': 0,
            });
            fail(
              'Repeated synthetic SSH $repetition: ${jsonEncode(status)}; ${jsonEncode(output)}',
            );
          }
          await Future<void>.delayed(const Duration(milliseconds: 30));
        }
      }
      final firstRemote = ['/usr/bin/printf', '%s', 'hosted-native-ok'];
      final first = await approve('核对测试服务器输出', firstRemote);
      final firstRun = <String, Object?>{
        'protocolVersion': 2,
        'command': 'run-use',
        'requestId': first,
        'operationId': 'hosted-first',
        'launch': launchPlan(firstRemote),
      };
      final accepted = await command(firstRun);
      expect(accepted['status'], 'accepted');
      final executionId = accepted['executionId'] as String;
      final deadline = DateTime.now().add(const Duration(seconds: 20));
      Map<String, dynamic> status;
      do {
        status = await command({
          'command': 'execution-status',
          'executionId': executionId,
        });
        if (status['executionState'] == 'exited' &&
            status['cleanupState'] == 'complete') {
          break;
        }
        if (!DateTime.now().isBefore(deadline)) {
          final output = await command({
            'command': 'execution-output',
            'executionId': executionId,
            'cursor': 0,
          });
          fail(
            'Hosted synthetic SSH did not finish: ${jsonEncode(status)}; ${jsonEncode(output)}',
          );
        }
        await Future<void>.delayed(const Duration(milliseconds: 30));
      } while (true);
      expect(status['exitCode'], 0);
      expect(status['outputAvailable'], isTrue);
      expect(jsonEncode(status), isNot(contains('supervisor')));
      expect(jsonEncode(status), isNot(contains('jobName')));
      final output = await command({
        'command': 'execution-output',
        'executionId': executionId,
        'cursor': 0,
        'limit': 16,
      });
      expect(
        utf8.decode([
          for (final dynamic chunk in output['chunks'] as List)
            ...base64Decode(chunk['dataBase64'] as String),
        ]),
        'hosted-native-ok',
      );
      final replay = await command(firstRun);
      expect(replay['duplicate'], isTrue);
      expect(replay['executionId'], executionId);
      await tester.tap(find.byKey(const ValueKey('nav-3')));
      await tester.pumpAndSettle();
      expect(find.byKey(ValueKey('history-document-$first')), findsOneWidget);
      expect(find.text('已成功 · 退出码 0'), findsWidgets);
      expect(find.text('北辰测试 SSH 私钥'), findsOneWidget);

      final secondRemote = ['/bin/sleep', '6'];
      final second = await approve('等待测试服务器任务结束', secondRemote);
      final running = await command({
        'protocolVersion': 2,
        'command': 'run-use',
        'requestId': second,
        'operationId': 'hosted-second',
        'launch': launchPlan(secondRemote),
      });
      expect(running['status'], 'accepted');
      final activeId = running['executionId'] as String;
      final startedBy = DateTime.now().add(const Duration(seconds: 15));
      while (true) {
        final current = service.owner.credentialExecutions.firstWhere(
          (e) => e.id == activeId,
        );
        if (current.state == 'running') break;
        expect(DateTime.now().isBefore(startedBy), isTrue);
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      await tester.pumpWidget(const SizedBox());
      await fixture.bootstrap.runtime!.stop();
      final repository = await EncryptedInformationRepository.open(
        fixture.root.path,
        WindowsDatabaseKeyStore('${fixture.root.path}/database-key.dpapi'),
      );
      final reopened = InformationService(repository: repository);
      try {
        final record = reopened.owner.credentialExecutions.firstWhere(
          (e) => e.id == activeId,
        );
        expect(record.state, 'unknown');
        expect(record.exitCode, isNull);
        expect(record.supervisorPid, isNotNull);
        expect(record.workerPid, isNotNull);
        expect(CredentialProcessJob.isActive(record.jobName!), isTrue);
        await reopened.owner.reconcileCredentialMaterialCleanup();
        expect(await Directory(record.materialLease!.path).exists(), isTrue);
        final end = DateTime.now().add(const Duration(seconds: 20));
        while (CredentialProcessJob.isActive(record.jobName!) != false) {
          expect(DateTime.now().isBefore(end), isTrue);
          await Future<void>.delayed(const Duration(milliseconds: 30));
        }
        await reopened.owner.reconcileCredentialMaterialCleanup();
        final cleaned = reopened.owner.credentialExecutions.firstWhere(
          (e) => e.id == activeId,
        );
        expect(cleaned.state, 'unknown');
        expect(cleaned.exitCode, isNull);
        expect(cleaned.cleanupState, 'complete');
        expect(await Directory(record.materialLease!.path).exists(), isFalse);
        expect(
          reopened.owner.credentialUseRequests.every(
            (r) => !r.attemptConsumed && r.protocolVersion == 2,
          ),
          isTrue,
        );
        expect(reopened.owner.credentialExecutions, hasLength(shortRuns + 2));
      } finally {
        await reopened.close();
        await repository.close();
      }
      debugPrint(
        'D8_NATIVE_VERIFIED native UI approval/history; separate AOT adapters; shipped worker; real localhost OpenSSH output; no replay; runtime stop/SQLCipher-DPAPI reopen retains active job materials then cleans without inventing exit status. Synthetic only; no Codex model/config.',
      );
    },
    timeout: const Timeout(Duration(minutes: 3)),
  );
}
