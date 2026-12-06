import 'dart:convert';
import 'dart:io';
import 'package:info_core/info_core.dart';
import 'package:info_remote/app_endpoint.dart';
import 'package:info_remote/owner_client.dart';
import 'package:info_server/mounted_database_key_store.dart';
import 'package:info_server/online_server.dart';
import 'package:info_server/server_configuration.dart';
import 'package:info_storage/info_storage.dart';
import 'package:info_workspace/approval_transport.dart';
import 'package:info_workspace/workspace_approvals.dart';
import 'package:test/test.dart';
import 'support/owner_agent_proxy.dart';
import 'support/tls_fixture.dart';

void main() {
  test(
    'compiled chiyo CLI uses loopback App endpoint across restart and session end',
    () async {
      final root = await Directory.systemTemp.createTemp('chiyo-remote-cli-');
      addTearDown(() => root.delete(recursive: true));
      await initializeServerSecrets('${root.path}/secrets');
      final fixture = await createTlsFixture(root);
      final tls = SecurityContext()
        ..useCertificateChain(fixture.certificate)
        ..usePrivateKey(fixture.privateKey);
      final trust = SecurityContext(withTrustedRoots: false)
        ..setTrustedCertificates(fixture.ca);
      final ownerToken = base64Url
          .encode(await File('${root.path}/secrets/owner.token').readAsBytes())
          .replaceAll('=', '');
      final keys = MountedDatabaseKeyStore('${root.path}/secrets/database.key');
      var repo = await EncryptedInformationRepository.openOnline(
        '${root.path}/data',
        keys,
      );
      var runtime = await OnlineInformationRuntime.open(repository: repo);
      var server = await OnlineServer.start(
        runtime: runtime,
        tls: tls,
        ownerToken: ownerToken,
        serverId: 'remote-cli-synthetic-server',
      );
      final port = server.port;
      final address = Uri.parse('https://127.0.0.1:$port');
      var owner = await OwnerClient.connect(
        address: address,
        token: ownerToken,
        trust: trust,
      );
      final proxy = await OwnerAgentProxy.start(() => owner);
      final cliDirectory = Directory('../../packages/info_cli').absolute;
      final executable =
          '${root.path}/chiyo${Platform.isWindows ? '.exe' : ''}';
      final built = await Process.run(Platform.resolvedExecutable, [
        'compile',
        'exe',
        'bin/chiyo.dart',
        '-o',
        executable,
      ], workingDirectory: cliDirectory.path);
      expect(built.exitCode, 0, reason: 'Compile actual CLI: ${built.stderr}');

      final endpointDir = Directory('${root.path}/endpoint');
      final stateDir = Directory('${root.path}/state');

      Future<(int, Map<String, dynamic>)> runCli(
        List<String> args, {
        String? sessionToken,
        int? expectedExitCode,
      }) async {
        final process = await Process.run(
          executable,
          [...args, '--json'],
          workingDirectory: root.path,
          environment: {
            'CHIYO_CONNECTION_DIRECTORY': endpointDir.path,
            'CHIYO_STATE_DIR': stateDir.path,
            if (sessionToken != null) 'CHIYO_SESSION_TOKEN': sessionToken,
          },
        );
        if (expectedExitCode != null) {
          expect(
            process.exitCode,
            expectedExitCode,
            reason:
                'exit=${process.exitCode} stdout=${process.stdout} stderr=${process.stderr}',
          );
        }
        final outText = '${process.stdout}'.trim();
        final decoded = outText.isEmpty
            ? <String, dynamic>{}
            : jsonDecode(outText) as Map<String, dynamic>;
        return (process.exitCode, decoded);
      }

      try {
        final item = await runtime.run(
          () => runtime.service.owner.createInformation(
            'Synthetic remote server',
            'Remote CLI proof',
            [
              const FieldInput('Address', '', 'SYNTHETIC_SELECTED_VALUE'),
              const FieldInput('Account', '', 'SYNTHETIC_UNSELECTED_VALUE'),
            ],
          ),
        );
        final endpoint = AppEndpoint(
          port: proxy.server.port,
          pid: pid,
          token: proxy.profile.deviceToken,
          libraryId: proxy.profile.serverId,
        );
        await AppEndpointStore(endpointDir.path).publish(endpoint);
        expect(
          await File('${endpointDir.path}/agent-connection.json').exists(),
          isFalse,
        );
        expect(
          await File('${endpointDir.path}/app-endpoint.json').exists(),
          isTrue,
        );

        final (startCode, started) = await runCli([
          'chat',
          'start',
          '--agent',
          'Trial Agent',
          '--label',
          'Remote CLI proof',
        ], expectedExitCode: 0);
        expect(startCode, 0);
        final sessionData = started['data'] as Map<String, dynamic>;
        final sessionToken = sessionData['sessionToken'] as String;
        expect(sessionToken, isNotEmpty);

        for (final cmd in [
          ['connection', 'show'],
          ['catalog', 'list'],
          ['directories', 'list'],
          ['templates', 'list'],
        ]) {
          final (_, result) = await runCli(
            cmd,
            sessionToken: sessionToken,
            expectedExitCode: 0,
          );
          expect(result['ok'], isTrue, reason: jsonEncode(result));
          final encoded = jsonEncode(result);
          expect(encoded, isNot(contains('SYNTHETIC_SELECTED_VALUE')));
          expect(encoded, isNot(contains(ownerToken)));
        }

        final fieldsFile = File('${root.path}/fields.json');
        await fieldsFile.writeAsString(
          jsonEncode({
            'fields': [
              for (final f in item.fields) {'itemId': item.id, 'fieldId': f.id},
            ],
          }),
        );
        final (_, req1) = await runCli([
          'access',
          'request',
          '--input',
          fieldsFile.path,
          '--purpose',
          'Verify selected fields',
          '--operation',
          'request-once',
        ], sessionToken: sessionToken);
        final requestId = (req1['data'] as Map<String, dynamic>)['requestId'] as String;
        expect(requestId, isNotEmpty);

        final (_, req2) = await runCli(
          [
            'access',
            'request',
            '--input',
            fieldsFile.path,
            '--purpose',
            'Verify selected fields',
            '--operation',
            'request-once',
          ],
          sessionToken: sessionToken,
          expectedExitCode: 0,
        );
        expect(
          (req2['data'] as Map<String, dynamic>)['requestId'],
          requestId,
        );

        final (waitCode, timedOut) = await runCli([
          'requests',
          'wait',
          requestId,
          '--timeout',
          '0',
        ], sessionToken: sessionToken);
        expect(waitCode, isNot(0));
        expect(
          (timedOut['error'] as Map<String, dynamic>?)?['code'] ??
              (timedOut['data'] as Map<String, dynamic>?)?['waitTimedOut'],
          isNotNull,
        );

        final (pendingCode, pendingRead) = await runCli([
          'access',
          'read',
          '--request',
          requestId,
          '--item',
          item.id,
          '--field',
          item.fields.first.id,
        ], sessionToken: sessionToken);
        expect(pendingCode, 0, reason: jsonEncode(pendingRead));
        expect(
          (pendingRead['data'] as Map<String, dynamic>)['status'],
          'pending',
        );
        expect(
          pendingRead['data'] as Map<String, dynamic>,
          isNot(contains('value')),
        );

        final review = approvalDetailFromJson(
          await owner.request(
            'GET',
            '/v1/owner/approvals/details/${Uri.encodeComponent(requestId)}',
          ),
        );
        await owner.request(
          'POST',
          '/v1/owner/approvals/decisions',
          approvalChangeToJson(
            WorkspaceApprovalChange(
              operationId: 'approve-cli',
              requestId: requestId,
              reviewToken: review.reviewToken,
              action: WorkspaceApprovalAction.approve,
              selected: [review.scopes.first.id],
              fieldMinutes: 10,
            ),
          ),
        );

        final (_, waited) = await runCli([
          'requests',
          'wait',
          requestId,
          '--timeout',
          '2',
        ], sessionToken: sessionToken, expectedExitCode: 0);
        expect(
          (waited['data'] as Map<String, dynamic>)['status'],
          'approved',
        );

        final (_, readFirst) = await runCli([
          'access',
          'read',
          '--request',
          requestId,
          '--item',
          item.id,
          '--field',
          item.fields.first.id,
        ], sessionToken: sessionToken, expectedExitCode: 0);
        expect(
          (readFirst['data'] as Map<String, dynamic>)['value'],
          'SYNTHETIC_SELECTED_VALUE',
        );

        final (secondCode, readSecond) = await runCli([
          'access',
          'read',
          '--request',
          requestId,
          '--item',
          item.id,
          '--field',
          item.fields.last.id,
        ], sessionToken: sessionToken);
        expect(secondCode, isNot(0), reason: jsonEncode(readSecond));

        owner.close();
        await server.close();
        await runtime.close();
        await repo.close();
        repo = await EncryptedInformationRepository.openOnline(
          '${root.path}/data',
          keys,
        );
        runtime = await OnlineInformationRuntime.open(repository: repo);
        server = await OnlineServer.start(
          runtime: runtime,
          tls: tls,
          ownerToken: ownerToken,
          serverId: 'remote-cli-synthetic-server',
          port: port,
        );
        owner = await OwnerClient.connect(
          address: address,
          token: ownerToken,
          trust: trust,
        );

        await runCli(
          ['chat', 'show'],
          sessionToken: sessionToken,
          expectedExitCode: 0,
        );
        final (_, afterRestart) = await runCli([
          'access',
          'read',
          '--request',
          requestId,
          '--item',
          item.id,
          '--field',
          item.fields.first.id,
        ], sessionToken: sessionToken, expectedExitCode: 0);
        expect(
          (afterRestart['data'] as Map<String, dynamic>)['value'],
          'SYNTHETIC_SELECTED_VALUE',
        );
        expect(repo.grantHistory, hasLength(1));

        await runCli(
          ['chat', 'end'],
          sessionToken: sessionToken,
          expectedExitCode: 0,
        );
        final (afterEndCode, afterEnd) = await runCli([
          'access',
          'read',
          '--request',
          requestId,
          '--item',
          item.id,
          '--field',
          item.fields.first.id,
        ], sessionToken: sessionToken);
        expect(afterEndCode, 3, reason: jsonEncode(afterEnd));

        await AppEndpointStore(endpointDir.path).clearIfOwned(endpoint);
        final (downCode, down) = await runCli([
          'chat',
          'start',
          '--agent',
          'Trial Agent',
          '--label',
          'App down check',
        ]);
        expect(downCode, 3, reason: jsonEncode(down));
        expect(
          (down['error'] as Map<String, dynamic>?)?['code'],
          'app_not_running',
        );

        if (await stateDir.exists()) {
          final stored = await stateDir
              .list(recursive: true)
              .where((e) => e is File)
              .cast<File>()
              .toList();
          for (final f in stored) {
            expect((await f.readAsString()).contains(ownerToken), isFalse);
          }
        }
      } finally {
        await proxy.close();
        owner.close();
        await server.close();
        await runtime.close();
        await repo.close();
      }
    },
    skip: Platform.isWindows ? 'Requires POSIX server secrets' : false,
    timeout: const Timeout(Duration(minutes: 2)),
  );
}
