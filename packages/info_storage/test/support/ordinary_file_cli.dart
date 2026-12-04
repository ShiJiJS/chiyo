import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// Independent HTTP client against `AgentServer`; keeps private session proofs
/// out of test callers.
class OrdinaryFileCli {
  OrdinaryFileCli._(this.port);
  final int port;
  final HttpClient _http = HttpClient()..connectionTimeout = const Duration(seconds: 3);
  String? _session;
  final Map<String, String> _tokens = {};

  static Future<OrdinaryFileCli> start(int port) async => OrdinaryFileCli._(port);

  Future<Map<String, dynamic>> _post(
    String path,
    Map<String, dynamic> body, {
    Duration timeout = const Duration(seconds: 15),
  }) async {
    HttpClientRequest? active;
    var expired = false;
    try {
      return await (() async {
        final request = active = await _http.post('127.0.0.1', port, path);
        if (expired) {
          request.abort();
          throw TimeoutException('Request expired');
        }
        request.followRedirects = false;
        request.headers.contentType = ContentType.json;
        request.write(jsonEncode(body));
        final response = await request.close().timeout(timeout);
        final text = await utf8.decoder.bind(response).join().timeout(timeout);
        return jsonDecode(text) as Map<String, dynamic>;
      })().timeout(timeout, onTimeout: () {
        expired = true;
        active?.abort();
        return {'status': 'service_unavailable'};
      });
    } on Object {
      return {'status': 'service_unavailable'};
    }
  }

  Future<Map<String, dynamic>> command(Map<String, dynamic> input) async {
    final cmd = input['command'] as String;
    switch (cmd) {
      case 'catalog':
        return _post('/catalog', {'protocolVersion': 2});
      case 'session':
        final res = await _post('/session', {
          'chatLabel': input['chatLabel'],
        });
        final secret = res.remove('sessionSecret');
        res.remove('endCapability');
        if (res['status'] == 'ok' && secret is String) {
          _session = secret;
        }
        return res;
      case 'request':
        return _post('/request', {
          'protocolVersion': 2,
          'sessionSecret': _session,
          ...input,
        });
      case 'claim':
        final requestId = input['requestId'] as String;
        final res = await _post('/claim', {
          'sessionSecret': _session,
          'requestId': requestId,
        });
        final token = res.remove('token');
        if (res['status'] == 'ok' && token is String) {
          _tokens[requestId] = token;
        }
        return res;
      case 'read':
        final requestId = input['requestId'] as String;
        final token = _tokens[requestId];
        if (token == null) return {'status': 'unauthorized'};
        return _post('/read', {
          'token': token,
          'itemId': input['itemId'],
          'fieldId': input['fieldId'],
        });
      case 'file-fetch':
      case 'file-status':
      case 'file-release':
        final action = cmd.substring('file-'.length);
        final res = await _post(
          '/information-file/$action',
          {'protocolVersion': 2, 'sessionSecret': _session, ...input},
          timeout: const Duration(seconds: 30),
        );
        if (res.length == 1 && res['status'] == 'service_unavailable') {
          if (action == 'status') return res;
          return {
            'protocolVersion': 2,
            'status': 'failed',
            'errorCode': 'delivery_unknown',
            'retryable': false,
            'operationClaimed': true,
            if (cmd == 'file-fetch') 'operationId': input['operationId'],
            if (cmd != 'file-fetch') 'deliveryId': input['deliveryId'],
          };
        }
        return res;
      default:
        throw UnsupportedError('Unsupported command: $cmd');
    }
  }

  Future<void> close() async {
    _http.close(force: true);
  }
}
