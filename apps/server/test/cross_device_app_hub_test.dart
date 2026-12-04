import 'dart:io';
import 'package:info_cli/chiyo_cli.dart';
import 'package:info_core/info_core.dart';
import 'package:info_remote/app_endpoint.dart';
import 'package:info_remote/owner_client.dart';
import 'package:info_workspace/approval_transport.dart';
import 'package:info_workspace/workspace_approvals.dart';
import 'package:test/test.dart';
import 'support/device_credential_fixture.dart';

void main() {
  test(
    'Device A CLI routes through Device A App hub and can be approved by Device B Owner client on the shared server',
    () async {
      final f = await DeviceCredentialFixture.create(replication: true);
      addTearDown(f.dispose);

      final item = await f.runtime.run(
        () => f.runtime.service.owner.createInformation(
          'Shared server target',
          'Cross-device approval check',
          [
            const FieldInput('Host', '', '10.0.0.42'),
            const FieldInput('Token', '', 'SYNTHETIC_CROSS_DEVICE_SECRET'),
          ],
        ),
      );

      final endpointDir = Directory('${f.root.path}/device-a-endpoint');
      final stateDir = Directory('${f.root.path}/device-a-state');
      await f.publishEndpoint(endpointDir, index: 0);

      Future<ChiyoRunResult> cliA(
        List<String> args, {
        String? sessionToken,
      }) => ChiyoCli(
        environment: {
          'CHIYO_CONNECTION_DIRECTORY': endpointDir.path,
          'CHIYO_STATE_DIR': stateDir.path,
          if (sessionToken != null) 'CHIYO_SESSION_TOKEN': sessionToken,
        },
      ).run([...args, '--json']);

      final started = await cliA([
        'chat',
        'start',
        '--agent',
        'Device A Agent',
        '--label',
        'Cross-device workflow',
      ]);
      expect(started.exitCode, 0, reason: started.render());
      final startData = started.output['data'] as Map<String, dynamic>;
      expect(startData['mode'], 'server');
      expect(startData['approvalLocation'], 'server');
      final sessionToken = startData['sessionToken'] as String;
      expect(sessionToken, isNotEmpty);

      final requested = await cliA([
        'access',
        'request',
        '--item',
        item.id,
        '--field',
        item.fields.first.id,
        '--purpose',
        'Read host address from Device A',
        '--operation',
        'cross-device-op-1',
      ], sessionToken: sessionToken);
      expect(requested.exitCode, 0, reason: requested.render());
      final requestId =
          (requested.output['data'] as Map<String, dynamic>)['requestId']
              as String;

      // Device B signs in as an independent Owner client to the same server
      // and approves Device A's pending request.
      final ownerB = await OwnerClient.connect(
        address: f.owner.address,
        token: f.token,
        trust: f.trust,
      );
      addTearDown(ownerB.close);

      final pending = approvalResultsFromJson(
        await ownerB.request('POST', '/v1/owner/approvals/query', {}),
      );
      expect(pending.items.any((entry) => entry.id == requestId), isTrue);

      final detail = approvalDetailFromJson(
        await ownerB.request('GET', '/v1/owner/approvals/details/$requestId'),
      );
      await ownerB.request(
        'POST',
        '/v1/owner/approvals/decisions',
        approvalChangeToJson(
          WorkspaceApprovalChange(
            operationId: 'device-b-approve',
            requestId: requestId,
            reviewToken: detail.reviewToken,
            action: WorkspaceApprovalAction.approve,
            selected: [detail.scopes.first.id],
            fieldMinutes: 10,
          ),
        ),
      );

      final read = await cliA([
        '--session',
        sessionToken,
        'access',
        'read',
        '--request',
        requestId,
        '--item',
        item.id,
        '--field',
        item.fields.first.id,
      ]);
      expect(read.exitCode, 0, reason: read.render());
      expect((read.output['data'] as Map<String, dynamic>)['value'], '10.0.0.42');
      expect(read.render(), isNot(contains(f.token)));
      expect(read.render(), isNot(contains(f.endpoints.first.token)));
      expect(read.render(), isNot(contains('SYNTHETIC_CROSS_DEVICE_SECRET')));

      // Stopping Device A's loopback App hub blocks CLI access immediately.
      await f.appServers.first.close();
      await AppEndpointStore(endpointDir.path).clearIfOwned(f.endpoints.first);
      final down = await cliA([
        '--session',
        sessionToken,
        'catalog',
        'list',
      ]);
      expect(down.exitCode, 3, reason: down.render());
      expect(
        (down.output['error'] as Map<String, dynamic>?)?['code'],
        'app_not_running',
      );
    },
  );
}
