import 'dart:convert';
import 'package:info_core/info_core.dart';
import 'package:test/test.dart';
import 'fixtures/ssh_session_fixture.dart' show knownHostBytes;

void main() {
  test(
    'SSH session grant is scoped to device/chat/version/target, survives unrelated host updates, and supports local known_hosts toggle',
    () async {
      var now = DateTime.utc(2026, 11, 14);
      final service = InformationService(
        repository: MemoryInformationRepository(),
        clock: () => now,
      );
      addTearDown(service.close);
      final session = service.agent.openSession('Synthetic SSH');
      final stranger = service.agent.openSession('Synthetic SSH');
      const device = 'AAAAAAAAAAAAAAAAAAAAAA';
      var credential = await service.owner.createStringCredential(
        name: 'SSH login',
        publicPurpose: 'Test',
        secret: 'synthetic-password',
      );
      credential = await service.owner.updateCredentialMetadata(
        credential.id,
        credential.revision,
        name: credential.name,
        publicPurpose: credential.publicPurpose,
        privateNote: '',
        suggestedBinding: '',
        discoverable: true,
      );
      await service.owner.configureSshKnownHosts(
        'fixture',
        knownHostBytes(),
      );
      final input = CredentialBatchInput.fromJson({
        'protocolVersion': 3,
        'purpose': 'Install synthetic package',
        'agentName': 'Test Agent',
        'externalChatId': 'ssh-test',
        'items': [
          {
            'credentialId': credential.id,
            'version': credential.version,
            'destination': {
              'via': 'ssh',
              'target': SshSessionTarget(
                host: 'example.test',
                port: 22,
                user: 'fixture',
                authentication: 'password',
                credentialUse: 'login',
                validity: 'session',
              ).toJson(),
            },
          },
        ],
      });
      var request = await service.agent.requestCredentialBatch(
        session,
        device,
        input,
        operationId: 'request',
      );
      expect(request.items.single.destination.ssh!.host, 'example.test');
      expect(request.items.single.destination.ssh!.trustId, isNull);
      expect(
        () => service.agent.checkSshSessionGrant(session, device, request.id),
        throwsA(isA<CredentialUseFailure>()),
      );
      request = await service.owner.decideCredentialBatch(
        request.id,
        operationId: 'approve',
        revision: request.revision,
        approvedItems: [request.items.single.id],
        lifetime: null,
      );
      expect(request.items.single.expiresAt, isNull);
      now = now.add(const Duration(days: 5));
      expect(
        service.agent.checkSshSessionGrant(
          session,
          device,
          request.id,
        )['status'],
        'ok',
      );
      expect(
        () => service.agent.checkSshSessionGrant(stranger, device, request.id),
        throwsA(isA<CredentialUseFailure>()),
      );
      expect(
        () => service.agent.checkSshSessionGrant(
          session,
          'BBBBBBBBBBBBBBBBBBBBBB',
          request.id,
        ),
        throwsA(isA<CredentialUseFailure>()),
      );
      final context = SshSessionOperationContext(
        kind: 'run',
        sessionId: 'ssh-test',
        runId: 'run-one',
        digest: 'sha256:${'a' * 64}',
        byteLength: 9,
      );
      final run = await service.agent.beginCredentialBatchOperation(
        session,
        device,
        request.id,
        operationId: 'run-one',
        sshContext: context,
      );
      await expectLater(
        service.agent.claimCredentialBatchMaterials(device, run.privateProof!, {
          'b1': request.items.single.destination,
        }),
        throwsA(isA<CredentialUseFailure>()),
      );
      await service.agent.authorizeCredentialBatchInput(
        device,
        run.privateProof!,
      );
      await service.agent.finishCredentialBatchOperation(
        device,
        run.privateProof!,
        CredentialBatchOperationState.filled,
        itemResults: {'b1': 'sent'},
      );
      final duplicate = await service.agent.beginCredentialBatchOperation(
        session,
        device,
        request.id,
        operationId: 'run-one',
        sshContext: context,
      );
      expect(duplicate.privateProof, isNull);
      expect(duplicate.operation.materialClaimed, isFalse);
      expect(duplicate.operation.sshContext!.kind, 'run');
      final sudoRequest = await service.agent.requestCredentialBatch(
        session,
        device,
        CredentialBatchInput.fromJson({
          'protocolVersion': 3,
          'purpose': 'Synthetic sudo',
          'agentName': 'Test Agent',
          'externalChatId': 'ssh-test',
          'items': [
            {
              'credentialId': credential.id,
              'version': credential.version,
              'destination': {
                'via': 'ssh',
                'target': SshSessionTarget(
                  host: 'example.test',
                  port: 22,
                  user: 'fixture',
                  authentication: 'password',
                  credentialUse: 'sudo',
                  validity: 'session',
                ).toJson(),
              },
            },
          ],
        }),
        operationId: 'sudo-request',
      );
      final sudoApproved = await service.owner.decideCredentialBatch(
        sudoRequest.id,
        operationId: 'sudo-approve',
        revision: sudoRequest.revision,
        approvedItems: ['b1'],
        lifetime: null,
      );
      final sudoOperation = await service.agent.beginCredentialBatchOperation(
        session,
        device,
        sudoRequest.id,
        operationId: 'sudo-use',
        sshContext: SshSessionOperationContext(
          kind: 'credential',
          sessionId: 'ssh-test',
          runId: 'run-one',
          actionId: 'action-one',
          digest: 'sha256:${'b' * 64}',
        ),
      );
      await service.agent.claimCredentialBatchMaterials(
        device,
        sudoOperation.privateProof!,
        {'b1': sudoApproved.items.single.destination},
      );
      await expectLater(
        service.agent.authorizeCredentialBatchInput(
          device,
          sudoOperation.privateProof!,
        ),
        throwsA(isA<CredentialUseFailure>()),
      );
      await service.agent.authorizeCredentialBatchInput(
        device,
        sudoOperation.privateProof!,
        sshLoginSession: session,
        sshLoginRequestId: request.id,
      );
      await service.owner.revokeCredentialBatch(
        sudoRequest.id,
        operationId: 'sudo-revoke',
        revision: sudoApproved.revision,
        itemIds: ['b1'],
      );
      await expectLater(
        service.agent.authorizeCredentialBatchInput(
          device,
          sudoOperation.privateProof!,
          sshLoginSession: session,
          sshLoginRequestId: request.id,
        ),
        throwsA(isA<CredentialUseFailure>()),
      );
      // Updating the trusted host list (e.g. adding another server) must NOT
      // invalidate existing approved SSH grants for unrelated servers.
      final extraHost = utf8.encode(
        '${utf8.decode(knownHostBytes())}\nsecond.example ${utf8.decode(knownHostBytes()).trim().split(RegExp(r'\s+')).skip(1).join(' ')}\n',
      );
      await service.owner.configureSshKnownHosts('updated', extraHost);
      final afterUpdate = service.agent.checkSshSessionGrant(
        session,
        device,
        request.id,
        includeTrust: true,
      );
      expect(afterUpdate['status'], 'ok');
      expect(base64Decode(afterUpdate['knownHostsBase64'] as String), extraHost);
      expect(afterUpdate['allowLocalKnownHosts'], isFalse);

      // Clearing managed known_hosts blocks SSH when local fallback is disabled.
      await service.owner.clearSshKnownHosts();
      expect(
        () => service.agent.checkSshSessionGrant(session, device, request.id),
        throwsA(
          isA<CredentialUseFailure>().having(
            (e) => e.code,
            'code',
            'receiver_not_ready',
          ),
        ),
      );

      // Enabling local ~/.ssh/known_hosts fallback allows checking and serving
      // the grant even when managed known_hosts is empty.
      await service.owner.setSshAllowLocalKnownHosts(true);
      final withLocal = service.agent.checkSshSessionGrant(
        session,
        device,
        request.id,
        includeTrust: true,
      );
      expect(withLocal['status'], 'ok');
      expect(withLocal['allowLocalKnownHosts'], isTrue);
      expect(base64Decode(withLocal['knownHostsBase64'] as String), isEmpty);
    },
  );

  test(
    'mergeSshKnownHosts appends new entries, deduplicates repeats, un-revokes matching keys, and rejects invalid lines',
    () {
      final first = knownHostBytes();
      final parts = utf8.decode(first).trim().split(RegExp(r'\s+'));
      final keyType = parts[1];
      final keyBlob = parts[2];
      final second = utf8.encode('second.example $keyType $keyBlob\n');

      final merged = mergeSshKnownHosts(first, second);
      final mergedText = utf8.decode(merged);
      expect(mergedText, contains(parts[0]));
      expect(mergedText, contains('second.example'));

      // Exact duplicate does not add another copy.
      final deduped = mergeSshKnownHosts(merged, second);
      expect(
        const LineSplitter()
            .convert(utf8.decode(deduped))
            .where((l) => l.trim().startsWith('second.example'))
            .length,
        1,
      );

      // Re-adding a non-revoked entry replaces a matching @revoked line.
      final revoked = utf8.encode('@revoked second.example $keyType $keyBlob\n');
      final restored = utf8.decode(mergeSshKnownHosts(revoked, second));
      expect(restored, isNot(contains('@revoked')));
      expect(restored, contains('second.example $keyType $keyBlob'));

      // Invalid input fails closed.
      expect(
        () => mergeSshKnownHosts(first, utf8.encode('bad-host not-a-key\n')),
        throwsA(isA<AccessFailure>()),
      );
    },
  );
}
