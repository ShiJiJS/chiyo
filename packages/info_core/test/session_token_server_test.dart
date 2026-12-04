import 'dart:convert';
import 'dart:io';
import 'package:info_core/agent_server.dart';
import 'package:info_core/info_core.dart';
import 'package:test/test.dart';

void main() {
  test(
    '/session/start issues sessionToken, supports metadata on /session/check, and closes cleanly',
    () async {
      final service = InformationService.fictional();
      final closed = <String>[];
      final server = await AgentServer.start(
        service.agent,
        port: 0,
        modeInfo: () => (
          mode: 'local',
          approvalLocation: 'local-app',
          libraryId: 'local-test-library',
        ),
        onSessionClosed: closed.add,
      );
      final http = HttpClient();
      addTearDown(() async {
        http.close(force: true);
        await server.close();
        await service.close();
      });

      Future<Map<String, dynamic>> call(
        String path,
        Map<String, Object?> body,
      ) async {
        final request = await http.post('127.0.0.1', server.port, path);
        request.headers.contentType = ContentType.json;
        request.write(jsonEncode(body));
        return jsonDecode(await utf8.decoder.bind(await request.close()).join())
            as Map<String, dynamic>;
      }

      final started = await call('/session/start', {
        'agentName': 'Test Agent',
        'chatLabel': 'Deploy check',
      });
      expect(started['status'], 'ok');
      expect(started['sessionToken'], isA<String>());
      expect(started.containsKey('sessionSecret'), isFalse);
      expect(started.containsKey('endCapability'), isFalse);
      expect((started['chatId'] as String).startsWith('chat-'), isTrue);
      expect(started['agentName'], 'Test Agent');
      expect(started['mode'], 'local');
      expect(started['approvalLocation'], 'local-app');
      expect(started['libraryId'], 'local-test-library');

      final token = started['sessionToken'] as String;
      final checked = await call('/session/check', {'sessionToken': token});
      expect(checked['status'], 'ok');
      expect(checked['chatId'], started['chatId']);
      expect(checked['agentName'], 'Test Agent');
      expect(checked['chatLabel'], 'Deploy check');
      expect(checked['mode'], 'local');

      final requested = await call('/request', {
        'sessionToken': token,
        'purpose': 'Read host',
        'fields': [
          {'itemId': 'demo-server', 'fieldId': 'host'},
        ],
      });
      expect(requested['status'], 'pending');

      final conflicted = await call('/session/check', {
        'sessionToken': token,
        'sessionSecret': token,
      });
      expect(conflicted['status'], 'invalid_request');

      final ended = await call('/session/close', {'sessionToken': token});
      expect(ended['status'], 'ended');
      expect(closed, [token]);

      final afterEnd = await call('/session/check', {'sessionToken': token});
      expect(afterEnd['status'], 'unauthorized');
    },
  );

  test(
    'AgentServer upstreamHandler proxies session/catalog calls while keeping /health local and merging /capabilities',
    () async {
      final localService = InformationService.fictional();
      final forwarded = <String>[];
      final server = await AgentServer.start(
        localService.agent,
        port: 0,
        enableReusableCredentialUse: true,
        enableCredentialBatches: true,
        modeInfo: () => (
          mode: 'server',
          approvalLocation: 'server',
          libraryId: 'srv-1234567890123456',
        ),
        upstreamHandler: (path, body) async {
          forwarded.add(path);
          if (path == '/capabilities') {
            return {
              'protocolVersion': 1,
              'status': 'ok',
              'protocolVersions': [1, 2],
              'capabilities': ['agent-record-queries.v1', 'server-only.v1'],
            };
          }
          if (path == '/session/start') {
            return {
              'status': 'ok',
              'sessionToken': 'remote-token-123',
              'chatId': 'chat-remote',
              'agentName': body['agentName'],
              'chatLabel': body['chatLabel'],
            };
          }
          return {'status': 'ok', 'path': path};
        },
      );
      final http = HttpClient();
      addTearDown(() async {
        http.close(force: true);
        await server.close();
        await localService.close();
      });

      Future<Map<String, dynamic>> call(
        String path,
        Map<String, Object?> body,
      ) async {
        final request = await http.post('127.0.0.1', server.port, path);
        request.headers.contentType = ContentType.json;
        request.write(jsonEncode(body));
        return jsonDecode(await utf8.decoder.bind(await request.close()).join())
            as Map<String, dynamic>;
      }

      final health = await call('/health', {});
      expect(health['status'], 'ok');
      expect(forwarded, isEmpty);

      final caps = await call('/capabilities', {});
      expect(caps['status'], 'ok');
      expect(
        caps['capabilities'],
        containsAll(['server-only.v1', 'ssh-interactive-sessions.v1']),
      );
      expect(forwarded, ['/capabilities']);

      final started = await call('/session/start', {
        'agentName': 'Remote Agent',
        'chatLabel': 'Sync check',
      });
      expect(started['sessionToken'], 'remote-token-123');
      expect(started['mode'], 'server');
      expect(started['approvalLocation'], 'server');
      expect(started['libraryId'], 'srv-1234567890123456');
      expect(forwarded, ['/capabilities', '/session/start']);
    },
  );
}
