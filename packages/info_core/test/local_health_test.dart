import 'dart:convert';
import 'dart:io';
import 'package:info_core/agent_server.dart';
import 'package:info_core/info_core.dart';
import 'package:test/test.dart';

void main() {
  test('authenticated readiness works independently of sessions', () async {
    final service = InformationService(
      repository: MemoryInformationRepository(),
    );
    final token = '${'d' * 22}.${'e' * 43}';
    const identity = 'local-readiness-fixture';
    final server = await AgentServer.start(
      service.agent,
      port: 0,
      connectionToken: token,
      libraryId: identity,
    );
    final client = HttpClient();
    addTearDown(() async {
      client.close(force: true);
      await server.close();
      await service.close();
    });
    Future<Map<String, dynamic>> call(
      String path, {
      String? bearer,
      String serverId = identity,
      Map<String, Object?> body = const {},
    }) async {
      final request = await client.post('127.0.0.1', server.port, path);
      request.headers.contentType = ContentType.json;
      request.headers.set('authorization', 'Bearer ${bearer ?? token}');
      request.headers.set('x-chiyo-server-id', serverId);
      request.write(jsonEncode(body));
      final response = await request.close();
      expect(response.headers.value('x-chiyo-server-id'), identity);
      return jsonDecode(await utf8.decoder.bind(response).join())
          as Map<String, dynamic>;
    }

    expect(await call('/health'), {'protocolVersion': 1, 'status': 'ok'});
    expect((await call('/health', bearer: 'wrong'))['status'], 'unauthorized');
    expect(
      (await call('/health', serverId: 'wrong'))['status'],
      'unauthorized',
    );
    expect(
      (await call('/health', body: {'unexpected': true}))['status'],
      'invalid_request',
    );

    final result = await call('/capabilities');
    expect(result['status'], 'ok');
    expect(result.containsKey('credentialTools'), isFalse);
    expect(service.owner.sessions, isEmpty);
  });
}
