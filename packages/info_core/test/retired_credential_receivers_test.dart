import 'dart:io';
import 'package:info_core/agent_server.dart';
import 'package:info_core/info_core.dart';
import 'package:test/test.dart';

Matcher _fails(String code) =>
    throwsA(isA<CredentialUseFailure>().having((e) => e.code, 'code', code));

void main() {
  test(
    'retired fixed-tool receivers are rejected across parsing and executable inspection',
    () async {
      final cases = <({String receiver, List<Object?> argv, Map<String, Object?> env})>[
        (
          receiver: 'gh_token',
          argv: ['api', 'user'],
          env: {
            'GH_TOKEN': {'secret': 'cred'},
          },
        ),
        (
          receiver: 'aws_shared_credentials',
          argv: ['sts', 'get-caller-identity'],
          env: {
            'AWS_SHARED_CREDENTIALS_FILE': {'file': 'cred'},
          },
        ),
        (
          receiver: 'ssh_identity',
          argv: [
            '-T',
            '-o',
            'BatchMode=yes',
            '-i',
            {'file': 'cred'},
            'user@example.invalid',
            'uname',
          ],
          env: const {},
        ),
      ];

      for (final item in cases) {
        final launch = {
          'receiver': item.receiver,
          'executable': Platform.resolvedExecutable,
          'argv': item.argv,
          'cwd': Directory.current.path,
          'env': item.env,
        };
        expect(
          () => CredentialLaunchPlan.parse(launch),
          _fails('unsupported_receiver'),
        );
        expect(
          () => CredentialUseInput.fromJson({
            'protocolVersion': 2,
            'command': 'request-use',
            'purpose': 'Retired receiver check',
            'credentials': [
              {'alias': 'cred', 'credentialId': 'c1', 'version': 1},
            ],
            'launch': launch,
          }),
          _fails('unsupported_receiver'),
        );
        await expectLater(
          inspectCredentialExecutable(Platform.resolvedExecutable, item.receiver),
          _fails('unsupported_receiver'),
        );
      }

      // Generic program receivers inspect executable without version hard-locks
      // or binary SHA-256 freezing.
      for (final receiver in CredentialLaunchPlan.supportedReceivers) {
        final identity = await inspectCredentialExecutable(
          Platform.resolvedExecutable,
          receiver,
        );
        expect(identity.path, isNotEmpty);
        expect(identity.byteLength, isNull);
        expect(identity.modifiedMicros, isNull);
        expect(identity.sha256, isNull);
      }
    },
  );

  test(
    'capabilities advertise only generic program receivers and omit retired tool/session fields',
    () async {
      final service = InformationService(
        repository: MemoryInformationRepository(),
      );
      addTearDown(service.close);
      final protocol = AgentProtocol(
        service.agent,
        enableReusableCredentialUse: true,
        enableCredentialBatches: true,
      );
      final result = await protocol.dispatch('/capabilities', {});
      expect(result['status'], 'ok');
      expect(result['supportedCredentialReceivers'], [
        'program_stdin',
        'program_env',
        'program_file',
      ]);
      final caps = result['capabilities'] as List;
      expect(caps, isNot(contains('credential-tools.v1')));
      expect(caps, isNot(contains('credential-ssh-session-validity.v1')));
      expect(result.containsKey('credentialTools'), isFalse);
      expect(result.containsKey('sshGrantValidity'), isFalse);
    },
  );

  test(
    'archived fixed-tool history records remain readable in storage but cannot be executed',
    () async {
      final now = DateTime.utc(2026, 11, 1);
      final repo = MemoryInformationRepository();
      final service = InformationService(
        repository: repo,
        clock: () => now,
      );
      addTearDown(service.close);
      final cred = await service.owner.createStringCredential(
        name: 'Legacy Token',
        publicPurpose: 'Archived history',
        secret: 'synthetic-legacy-secret',
      );
      final archivedJson = <String, dynamic>{
        'protocolVersion': 2,
        'id': 'legacy-req-1',
        'chatLabel': 'Old chat',
        'purpose': 'Historical gh command',
        'alias': 'token',
        'credentialId': cred.id,
        'version': cred.version,
        'useGeneration': cred.useGeneration,
        'plan': {
          'receiver': 'gh_token',
          'executable': '/opt/homebrew/bin/gh',
          'argv': ['api', 'user'],
          'cwd': '/tmp',
          'env': {
            'GH_TOKEN': {'secret': 'token'},
          },
          'executableIdentity': {
            'path': '/opt/homebrew/bin/gh',
            'byteLength': 123,
            'modifiedMicros': 456,
            'sha256': 'sha256:${'a' * 64}',
          },
        },
        'createdAt': '2026-10-01T00:00:00.000Z',
        'requestExpiresAt': '2026-10-01T02:00:00.000Z',
        'fields': const [],
        'state': 'approved',
        'credentialApproved': true,
        'approvedFields': const [],
        'credentialExpiresAt': '2026-11-02T00:00:00.000Z',
        'executionId': null,
        'attemptConsumed': false,
        'invalidatedCode': null,
        'credentialName': cred.name,
        'decidedAt': '2026-10-01T00:01:00.000Z',
        'revokedAt': null,
        'attemptedAt': null,
      };

      // Archived gh_token, aws_shared_credentials, and ssh_identity deserialize cleanly.
      for (final receiver in ['gh_token', 'aws_shared_credentials', 'ssh_identity']) {
        final copy = Map<String, dynamic>.from(archivedJson);
        copy['plan'] = {
          ...(archivedJson['plan'] as Map<String, dynamic>),
          'receiver': receiver,
        };
        final loaded = CredentialUseRequest.fromJson(copy);
        expect(loaded.plan.receiver, receiver);
        expect(loaded.plan.isProgramReceiver, isFalse);
      }

      // Archived ssh_identity approved with session validity also deserializes cleanly.
      final sessionSshJson = <String, dynamic>{
        ...archivedJson,
        'id': 'legacy-ssh-session-1',
        'plan': {
          ...(archivedJson['plan'] as Map<String, dynamic>),
          'receiver': 'ssh_identity',
        },
        'credentialExpiresAt': null,
        'credentialValidity': 'session',
      };
      final sessionSsh = CredentialUseRequest.fromJson(sessionSshJson);
      expect(sessionSsh.plan.receiver, 'ssh_identity');
      expect(sessionSsh.credentialValidity, CredentialUseValidity.session);
      expect(sessionSsh.supportsSessionValidity, isTrue);

      final archived = CredentialUseRequest.fromJson(archivedJson);
      await repo.commitCredentialRuntime([archived, sessionSsh], const []);
      expect(service.owner.credentialUseRequests, hasLength(2));
      expect(service.owner.credentialUseRequests.first.plan.receiver, 'gh_token');
      expect(
        () => service.owner.checkCredentialUseEligibility(archived),
        _fails('unsupported_receiver'),
      );
      expect(
        () => service.owner.checkCredentialUseEligibility(sessionSsh),
        _fails('unsupported_receiver'),
      );
    },
  );
}
