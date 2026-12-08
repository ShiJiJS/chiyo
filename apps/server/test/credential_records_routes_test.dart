import 'dart:convert';
import 'package:info_core/info_core.dart';
import 'package:info_remote/owner_client.dart';
import 'package:info_workspace/credential_use_transport.dart';
import 'package:test/test.dart';
import 'support/device_credential_fixture.dart';

void main() {
  test(
    'authenticated records retain their original approval and history after encrypted restart without material',
    () async {
      final fixture = await DeviceCredentialFixture.create();
      addTearDown(fixture.dispose);
      final operation = await fixture.tokenOperation();
      final id = operation['requestId'] as String;
      final ref = fixture
          .runtime
          .service
          .owner
          .credentialUseRequests
          .single
          .credentialId;
      Future<String> records() async {
        final requests = await fixture.owner.request(
          'GET',
          '/v1/owner/credentials/$ref/requests',
        );
        final history = await fixture.owner.request(
          'GET',
          '/v1/owner/credentials/$ref/history',
        );
        expect(
          credentialUseRequestFromJson(
            (requests['requests'] as List).single,
          ).id,
          id,
        );
        expect(
          credentialUseHistoryFromJson(
            (history['history'] as List).single,
          ).grantId,
          id,
        );
        final encoded = jsonEncode([requests, history]);
        for (final secret in [
          'SYNTHETIC_LOST_CLAIM_TOKEN',
          'sessionSecret',
          'executionCapability',
          'deviceToken',
        ]) {
          expect(encoded, isNot(contains(secret)));
        }
        return encoded;
      }

      final before = await records();
      await fixture.reopen();
      expect(await records(), before);
      await expectLater(
        OwnerClient.connect(
          address: fixture.owner.address,
          token: fixture.profiles.first.deviceToken,
          trust: fixture.trust,
        ),
        throwsA(
          isA<RemoteFailure>().having((e) => e.code, 'code', 'unauthorized'),
        ),
      );
    },
  );

  test(
    'archived ssh_identity session-validity grants survive encrypted SQLCipher reopen and workspace projection',
    () async {
      final fixture = await DeviceCredentialFixture.create();
      addTearDown(fixture.dispose);
      final cred = await fixture.runtime.run(
        () => fixture.runtime.service.owner.createFileCredential(
          name: 'Legacy SSH Key',
          publicPurpose: 'Archived session SSH',
          fileName: 'id_ed25519',
          bytes: utf8.encode('SYNTHETIC-LEGACY-SSH-KEY'),
        ),
      );
      final archivedSessionSsh = CredentialUseRequest.fromJson({
        'protocolVersion': 2,
        'id': 'legacy-ssh-session-route-1',
        'chatLabel': 'Legacy SSH chat',
        'purpose': 'Historical SSH session',
        'alias': 'ssh_key',
        'credentialId': cred.id,
        'version': cred.version,
        'useGeneration': cred.useGeneration,
        'plan': {
          'receiver': 'ssh_identity',
          'executable': '/usr/bin/ssh',
          'argv': [
            '-T',
            '-i',
            {'file': 'ssh_key'},
            'deploy@example.invalid',
          ],
          'cwd': '/tmp',
          'env': <String, Object?>{},
          'executableIdentity': {
            'path': '/usr/bin/ssh',
            'byteLength': 1234,
            'modifiedMicros': 5678,
            'sha256': 'sha256:${'b' * 64}',
          },
        },
        'createdAt': '2026-10-01T00:00:00.000Z',
        'requestExpiresAt': '2026-10-01T02:00:00.000Z',
        'fields': const [],
        'state': 'approved',
        'credentialApproved': true,
        'approvedFields': const [],
        'credentialExpiresAt': null,
        'credentialValidity': 'session',
        'executionId': null,
        'attemptConsumed': false,
        'invalidatedCode': null,
        'credentialName': cred.name,
        'decidedAt': '2026-10-01T00:01:00.000Z',
        'revokedAt': null,
        'attemptedAt': null,
      });
      await fixture.runtime.run(
        () => fixture.repo.commitCredentialRuntime(
          [archivedSessionSsh],
          const [],
        ),
      );

      await fixture.reopen();
      expect(
        fixture.repo.credentialUseRequests.single.id,
        'legacy-ssh-session-route-1',
      );
      final requests = await fixture.owner.request(
        'GET',
        '/v1/owner/credentials/${cred.id}/requests',
      );
      final projected = credentialUseRequestFromJson(
        (requests['requests'] as List).single,
      );
      expect(projected.id, 'legacy-ssh-session-route-1');
      expect(projected.minutes, isNull);
      expect(projected.supportsSessionValidity, isTrue);
    },
  );
}
