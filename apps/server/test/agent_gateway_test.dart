import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'package:info_core/info_core.dart';
import 'package:info_server/mounted_database_key_store.dart';
import 'package:info_server/online_server.dart';
import 'package:info_server/server_configuration.dart';
import 'package:info_storage/info_storage.dart';
import 'package:test/test.dart';
import 'support/tls_fixture.dart';

void main() {
  late Directory root;
  late EncryptedInformationRepository repo;
  late InformationService service;
  late OnlineInformationRuntime runtime;
  late DatabaseKeyStore keyStore;
  late String ownerToken;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('chiyo-agent-gateway-');
    if (Platform.isWindows) {
      keyStore = WindowsDatabaseKeyStore(
        '${root.path}/fixture-key.dpapi',
        privateFile: true,
      );
      ownerToken = base64Url
          .encode(List.generate(32, (_) => Random.secure().nextInt(256)))
          .replaceAll('=', '');
    } else {
      await initializeServerSecrets('${root.path}/secrets');
      keyStore = MountedDatabaseKeyStore('${root.path}/secrets/database.key');
      ownerToken = base64Url
          .encode(await File('${root.path}/secrets/owner.token').readAsBytes())
          .replaceAll('=', '');
    }
    repo = await EncryptedInformationRepository.openOnline(
      '${root.path}/data',
      keyStore,
    );
    runtime = await OnlineInformationRuntime.open(repository: repo);
    service = runtime.service;
  });
  tearDown(() async {
    await runtime.close();
    await repo.close();
    await root.delete(recursive: true);
  });

  test(
    'HTTPS /v1/owner/agent/* requires Owner auth, drops /v1/agent/* and /v1/owner/devices, and survives restart',
    () async {
      final fixture = await createTlsFixture(root);
      final tls = SecurityContext()
        ..useCertificateChain(fixture.certificate)
        ..usePrivateKey(fixture.privateKey);
      final trust = SecurityContext(withTrustedRoots: false)
        ..setTrustedCertificates(fixture.ca);
      var server = await OnlineServer.start(
        runtime: runtime,
        tls: tls,
        ownerToken: ownerToken,
        serverId: 'synthetic-agent-gateway',
      );
      final client = HttpClient(context: trust);
      addTearDown(() async {
        client.close(force: true);
        await server.close();
      });
      Future<(int, Map<String, dynamic>)> call(
        String token,
        String path,
        Map<String, Object?> body, {
        String? origin,
        String? serverId,
        String method = 'POST',
      }) async {
        final request = await client.openUrl(
          method,
          Uri.parse('https://127.0.0.1:${server.port}$path'),
        );
        request.headers.set('authorization', 'Bearer $token');
        if (origin != null) request.headers.set('origin', origin);
        if (serverId != null) {
          request.headers.set('x-chiyo-server-id', serverId);
        }
        if (method == 'POST') {
          request.headers.contentType = ContentType.json;
          request.write(jsonEncode(body));
        }
        final response = await request.close();
        return (
          response.statusCode,
          jsonDecode(await utf8.decoder.bind(response).join())
              as Map<String, dynamic>,
        );
      }

      final item = await service.owner.createInformation(
        'Synthetic server',
        'Public purpose',
        [
          const FieldInput(
            'Address',
            'Public field description',
            'PRIVATE_SELECTED',
          ),
          const FieldInput('Other', '', 'PRIVATE_UNSELECTED'),
        ],
      );

      Future<(int, Map<String, dynamic>)> agent(
        String token,
        String path,
        Map<String, Object?> body,
      ) => call(token, '/v1/owner/agent$path', body);

      // Unauthenticated and old CLI-direct /v1/agent/* and /v1/owner/devices are rejected.
      expect((await agent('invalid', '/catalog', {})).$1, 401);
      expect((await call(ownerToken, '/v1/agent/catalog', {})).$1, 404);
      expect(
        (await call(ownerToken, '/v1/owner/devices', {}, method: 'GET')).$1,
        404,
      );
      expect(
        (await call(
          ownerToken,
          '/v1/owner/agent/catalog',
          {},
          origin: 'https://untrusted.invalid',
        )).$1,
        401,
      );
      expect(
        (await call(ownerToken, '/v1/owner/agent/session/start', {
          'chatLabel': 'Wrong host',
        }, serverId: 'another-host')).$1,
        409,
      );
      expect(service.owner.sessions, isEmpty);

      final catalog = await agent(ownerToken, '/catalog', {});
      expect(catalog.$1, 200);
      expect(jsonEncode(catalog.$2), contains('Public purpose'));
      expect(jsonEncode(catalog.$2), isNot(contains('PRIVATE_')));

      final capabilities = await agent(ownerToken, '/capabilities', {});
      expect(
        capabilities.$2['capabilities'],
        isNot(contains('agent-device-binding.v1')),
      );
      expect(
        capabilities.$2['capabilities'],
        contains('credential-use-reuse.v1'),
      );
      expect((await agent(ownerToken, '/approve', {})).$1, 409);

      final opened = (await agent(ownerToken, '/session/start', {
        'agentName': 'Test Agent',
        'chatLabel': 'Synthetic chat A',
      })).$2;
      final session = opened['sessionToken'] as String;
      expect(
        (await agent(ownerToken, '/session/check', {
          'sessionToken': session,
        })).$2['agentName'],
        'Test Agent',
      );

      final requestBody = {
        'sessionToken': session,
        'operationId': 'request-once',
        'purpose': 'Synthetic partial read',
        'fields': [
          for (final f in item.fields) {'itemId': item.id, 'fieldId': f.id},
        ],
      };
      final requested = await agent(ownerToken, '/request', requestBody);
      expect(requested.$1, 200);
      final requestId = requested.$2['requestId'] as String;
      expect(
        (await agent(ownerToken, '/request', requestBody)).$2,
        requested.$2,
      );
      expect(service.owner.requests, hasLength(1));

      final claimBody = {'sessionToken': session, 'requestId': requestId};
      expect(
        (await agent(ownerToken, '/claim', claimBody)).$2['error'],
        'pending',
      );
      final command = InformationApprovalCommand(
        operationId: 'synthetic-approval',
        requestId: requestId,
        action: InformationApprovalAction.approve,
        reviewToken: 'a' * 64,
        commandDigest: 'b' * 64,
        fields: [FieldRef(item.id, item.fields.first.id)],
        itemVersions: {item.id: item.version},
      );
      await runtime.run(() => service.owner.decideInformationRequest(command));
      await runtime.run(() => service.owner.decideInformationRequest(command));
      final grant = (await agent(ownerToken, '/claim', claimBody)).$2;
      expect(grant['status'], 'ok');
      expect((await agent(ownerToken, '/claim', claimBody)).$2, grant);

      final readBody = {
        'token': grant['token'],
        'itemId': item.id,
        'fieldId': item.fields.first.id,
      };
      expect(
        (await agent(ownerToken, '/read', {
          ...readBody,
          'fieldId': item.fields.last.id,
        })).$1,
        401,
      );
      expect(
        (await agent(ownerToken, '/read', readBody)).$2['value'],
        'PRIVATE_SELECTED',
      );

      // Reopen server over the same encrypted volume and verify session & grant survive.
      await server.close();
      await runtime.close();
      await repo.close();
      repo = await EncryptedInformationRepository.openOnline(
        '${root.path}/data',
        keyStore,
      );
      runtime = await OnlineInformationRuntime.open(repository: repo);
      service = runtime.service;
      server = await OnlineServer.start(
        runtime: runtime,
        tls: tls,
        ownerToken: ownerToken,
        serverId: 'synthetic-agent-gateway',
      );
      expect((await agent(ownerToken, '/claim', claimBody)).$2, grant);
      expect(
        (await agent(ownerToken, '/read', readBody)).$2['value'],
        'PRIVATE_SELECTED',
      );
      expect(
        (await agent(ownerToken, '/session/close', {
          'sessionToken': session,
        })).$1,
        200,
      );
      expect((await agent(ownerToken, '/read', readBody)).$1, 401);
      expect(repo.grantHistory, hasLength(1));
    },
  );
}
