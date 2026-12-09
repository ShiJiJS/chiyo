import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:info_core/info_core.dart';
import 'package:info_core/protocol_json.dart';
import 'package:info_remote/agent_connection.dart';
import 'package:info_remote/app_endpoint.dart';
import 'agent_client.dart';
import 'chiyo_command_line.dart';
import 'cli_state.dart';
import 'chrome_browser_fill.dart';
import 'chiyo_intents.dart';
import 'chiyo_programs.dart';
import 'chiyo_request_templates.dart';
import 'package:info_core/new_file_publish.dart' as file_publication;
import 'device_credential_batch_host.dart';
import 'ssh_session.dart';
part 'chiyo_fill.dart';
part 'chiyo_proposals.dart';
part 'chiyo_reveal.dart';
part 'chiyo_exec.dart';
part 'chiyo_templates.dart';
part 'chiyo_ssh.dart';

class ChiyoRunResult {
  const ChiyoRunResult(
    this.output,
    this.exitCode, {
    this.help,
    this.json = false,
  });
  final Map<String, Object?> output;
  final int exitCode;
  final String? help;
  final bool json;
  String render() {
    if (json) return jsonEncode(output);
    if (help != null) return help!;
    if (output['ok'] != true) {
      return (output['error'] as Map)['message'] as String;
    }
    // Structured human output keeps field names and full pagination visible.
    // No exception text, private context or transport credentials are included.
    return const JsonEncoder.withIndent('  ').convert(output['data']);
  }
}

class _PublicFailure implements Exception {
  const _PublicFailure(this.code, this.message, this.exitCode);
  final String code, message;
  final int exitCode;
}

class _ProtocolFailure implements Exception {
  const _ProtocolFailure(this.result);
  final Map<String, dynamic> result;
}

/// Public CLI workflow. Host context and transport are internal to business
/// commands; help parses without touching configuration or opening a session.
class ChiyoCli {
  ChiyoCli({Map<String, String>? environment, Stream<List<int>>? input})
    : environment = environment ?? Platform.environment,
      input = input ?? stdin;
  final Map<String, String> environment;
  final Stream<List<int>> input;
  final _grammar = ChiyoCommandLine();

  Future<ChiyoRunResult> run(List<String> arguments) async {
    ChiyoInvocation? invocation;
    AgentClient? client;
    try {
      invocation = _grammar.parse(arguments);
      if (invocation.help != null) {
        return ChiyoRunResult(
          {
            'schemaVersion': 1,
            'ok': true,
            'data': {'help': invocation.help},
          },
          0,
          help: invocation.help,
          json: invocation.json,
        );
      }
      if (const {
        'exec template',
        'ssh template',
        'fill template',
      }.contains(invocation.path)) {
        return await _requestTemplate(invocation);
      }
      if (invocation.path == 'chat start') return await _start(invocation);
      if (invocation.path == 'browsers list') {
        final address = _required(invocation, 'browser');
        final data = await ChromeBrowserFill(address).pages();
        return _success(data, invocation);
      }
      final token = _sessionToken(invocation);
      final endpoint = await _requireAppEndpoint();
      _activeEndpoint = endpoint;
      _sessionSecret = token;
      _cachedSession = null;
      final stateRoot = resolveChiyoCliStateDirectory(environment: environment);
      _intents = ChiyoIntentStore(
        Directory('${stateRoot.path}/chiyo-intents').absolute,
        chiyoIntentDigest({'session': token}),
      );
      final profile = endpoint.toLocalProfile();
      client = AgentClient.remote(
        profile,
        sessionSecret: token,
        requireSubmissionMetadata: true,
        hostedCredentialExecutions: true,
        deviceFileStateDirectory: Directory('${stateRoot.path}/device-files'),
      );
      _activeClient = client;
      if (invocation.path == 'connection show' ||
          invocation.path == 'chat show') {
        final info = await _sessionInfo(client);
        return _success({'status': 'ok', ...info.publicStatus}, invocation);
      }
      if (invocation.path == 'doctor') {
        return await _doctor(invocation, client);
      }
      if (const {
        'catalog list',
        'directories list',
        'credentials list',
        'templates list',
        'templates show',
        'templates examples',
      }.contains(invocation.path)) {
        await _sessionInfo(client);
      }
      final result = await _execute(invocation, client);
      if (result['status'] == 'service_unavailable' &&
          (result['errorCode'] == null ||
              result['errorCode'] == 'service_unavailable') &&
          !await _isLocalAppAlive(endpoint)) {
        throw const _PublicFailure(
          'app_not_running',
          '请先启动知予（Chiyo）桌面 App。',
          3,
        );
      }
      return _protocol(
        result,
        invocation,
        executing: {
          'fill run',
          'exec run',
          'credentials reveal read',
          'access read',
          'files fetch',
          'files release',
        }.contains(invocation.path),
      );
    } on _ProtocolFailure catch (error) {
      return _protocol(error.result, invocation!);
    } on ChiyoUsageFailure catch (error) {
      return _failure(
        'invalid_usage',
        error.message,
        2,
        invocation?.json ?? arguments.contains('--json'),
      );
    } on ChiyoIntentFailure catch (error) {
      return _failure(
        error.code,
        error.code == 'operation_conflict'
            ? '原操作编号已经用于另一份内容，请核对原记录。'
            : '无法保存或核对本次操作，因此没有再次提交。请先查询原操作。',
        error.code == 'operation_conflict' ? 8 : 3,
        invocation?.json ?? false,
      );
    } on _PublicFailure catch (error) {
      return _failure(
        error.code,
        error.message,
        error.exitCode,
        invocation?.json ?? false,
      );
    } on BrowserFillFailure catch (error) {
      return _failure(
        error.code,
        '浏览器或指定页面不可用；请核对控制地址和标签页。',
        3,
        invocation?.json ?? false,
      );
    } on CredentialUseFailure catch (error) {
      return _failure(
        error.code,
        '凭据或目标参数不正确；请查看此命令的 --help。',
        2,
        invocation?.json ?? false,
      );
    } on Object {
      // Never echo paths, protocol bodies, private references or raw exceptions.
      return _failure(
        'app_not_running',
        '当前无法连接知予桌面 App；请先启动知予桌面 App 或运行 chiyo doctor。',
        3,
        invocation?.json ?? arguments.contains('--json'),
      );
    } finally {
      client?.close();
    }
  }

  late ChiyoIntentStore _intents;
  late AppEndpoint _activeEndpoint;
  late String _sessionSecret;
  late AgentClient _activeClient;
  ({String chatId, String agentName, Map<String, Object?> publicStatus})?
  _cachedSession;

  String _sessionToken(ChiyoInvocation i) {
    final token =
        i.root['session'] as String? ?? environment['CHIYO_SESSION_TOKEN'];
    if (token == null || token.trim().isEmpty) {
      throw const _PublicFailure(
        'session_required',
        '缺少会话凭证。请先运行 chiyo chat start，并通过 CHIYO_SESSION_TOKEN 或 --session 传入返回的 sessionToken。',
        3,
      );
    }
    return token.trim();
  }

  Future<AppEndpoint> _requireAppEndpoint() async {
    final endpoint = await discoverAppEndpoint(environment: environment);
    if (endpoint == null) {
      throw const _PublicFailure(
        'app_not_running',
        '请先启动知予（Chiyo）桌面 App。',
        3,
      );
    }
    return endpoint;
  }

  Future<bool> _isLocalAppAlive(AppEndpoint endpoint) async {
    final conn = AgentConnection(endpoint.toLocalProfile());
    try {
      final result = await conn.call(
        '/health',
        const {},
        timeout: const Duration(seconds: 2),
      );
      return result['status'] == 'ok';
    } on Object {
      return false;
    } finally {
      conn.close();
    }
  }

  Future<({String chatId, String agentName, Map<String, Object?> publicStatus})>
  _sessionInfo(AgentClient client) async {
    if (_cachedSession != null) return _cachedSession!;
    final live = await client.execute({
      'command': 'session-check',
    }, maintainDeviceState: false);
    if (live['status'] == 'service_unavailable') {
      if (!await _isLocalAppAlive(_activeEndpoint)) {
        throw const _PublicFailure(
          'app_not_running',
          '请先启动知予（Chiyo）桌面 App。',
          3,
        );
      }
      throw _ProtocolFailure(live);
    }
    if (live['status'] != 'ok') {
      throw _ProtocolFailure(live);
    }
    final chatId = live['chatId'] as String? ?? '';
    final agentName = live['agentName'] as String? ?? '';
    final publicStatus = <String, Object?>{
      if (chatId.isNotEmpty) 'chatId': chatId,
      if (agentName.isNotEmpty) 'agentName': agentName,
      if (live['chatLabel'] is String) 'chatLabel': live['chatLabel'],
      if (live['mode'] != null) 'mode': live['mode'],
      if (live['libraryId'] != null) 'libraryId': live['libraryId'],
      if (live['approvalLocation'] != null)
        'approvalLocation': live['approvalLocation'],
      'executionDevice': live['executionDevice'] ?? Platform.localHostname,
    };
    return _cachedSession = (
      chatId: chatId,
      agentName: agentName,
      publicStatus: publicStatus,
    );
  }

  Future<ChiyoRunResult> _start(ChiyoInvocation i) async {
    if (i.root['session'] != null) {
      throw const ChiyoUsageFailure('新建聊天无需传 --session。');
    }
    final agent = _required(i, 'agent').trim();
    final label = _required(i, 'label').trim();
    final chat = (i.options['id'] as String?)?.trim();
    if (chat != null && (chat.isEmpty || !validChatId(chat))) {
      throw const ChiyoUsageFailure('--id 格式无效。');
    }
    final endpoint = await _requireAppEndpoint();
    final client = AgentClient.remote(
      endpoint.toLocalProfile(),
      sourceAgent: agent,
      externalChatId: chat ?? '',
    );
    try {
      final result = await client.execute({
        'command': 'session-start',
        'agentName': agent,
        'chatLabel': label,
        'externalChatId': ?chat,
      }, maintainDeviceState: false);
      if (result['status'] == 'service_unavailable') {
        if (!await _isLocalAppAlive(endpoint)) {
          throw const _PublicFailure(
            'app_not_running',
            '请先启动知予（Chiyo）桌面 App。',
            3,
          );
        }
        return _protocol(result, i);
      }
      if (result['status'] != 'ok') return _protocol(result, i);
      return _success({
        'status': 'created',
        'sessionToken': result['sessionToken'],
        'chatId': ?result['chatId'],
        'agentName': result['agentName'] ?? agent,
        'mode': ?result['mode'],
        'libraryId': ?result['libraryId'],
        'approvalLocation': ?result['approvalLocation'],
        'executionDevice': result['executionDevice'] ?? Platform.localHostname,
        'next': '后续命令请通过环境变量 CHIYO_SESSION_TOKEN 或 --session 参数传入该 sessionToken。',
      }, i);
    } finally {
      client.close();
    }
  }

  Future<Map<String, dynamic>> _execute(
    ChiyoInvocation i,
    AgentClient client,
  ) async {
    if (i.path.startsWith('ssh ')) return _sshCommand(i, client);
    final o = i.options;
    final id = o.rest.isEmpty ? null : o.rest.single;
    switch (i.path) {
      case 'chat end':
        return client.execute({
          'command': 'session-close',
        }, maintainDeviceState: false);
      case 'catalog list':
        return client.execute({
          'command': 'catalog',
          'protocolVersion': 2,
          if (o['query'] != null) 'query': o['query'],
          if (o['directory'] != null) 'directoryId': o['directory'],
          if (o['template'] != null) 'typeId': o['template'],
          if (o['tag'] != null) 'tagId': o['tag'],
          ..._page(i),
        });
      case 'directories list':
        return client.execute({'command': 'directory-list'});
      case 'credentials list':
        return client.execute({
          'command': 'credential-catalog',
          if (o['query'] != null) 'query': o['query'],
          if (o['directory'] != null) 'directoryId': o['directory'],
          if (o['cursor'] != null) 'cursor': o['cursor'],
          'limit': _integer(i, 'limit', 1, 100),
        });
      case 'templates list':
        return client.execute({
          'command': 'template-list',
          ..._page(i),
          if (o['plugin'] != null) 'packageId': o['plugin'],
        });
      case 'templates show':
        final result = await client.execute({
          'command': 'template-read',
          'templateId': id,
        });
        if (result['status'] != 'ok' ||
            result['template'] is! Map<String, dynamic>) {
          return result;
        }
        return {
          ...result,
          'template': _publicProposalTemplate(
            result['template'] as Map<String, dynamic>,
          ),
        };
      case 'templates examples':
        final result = await client.execute({
          'command': 'template-read',
          'templateId': id,
        });
        if (result['status'] != 'ok') return result;
        final template = _publicProposalTemplate(
          result['template'] as Map<String, dynamic>? ?? result,
        );
        return {
          'status': 'ok',
          'templateId': id,
          'workflow': template['workflow'],
          if (template['submissionExample'] != null)
            'submissionExample': template['submissionExample'],
          if (template['submissionExamples'] != null)
            'submissionExamples': template['submissionExamples'],
          if (template['definition'] case final Map definition) ...{
            'instructions': definition['instructions'],
            'example': definition['example'],
          },
        };
      case 'requests list':
        return client.execute({
          'command': 'requests-list',
          ..._page(i),
          if (o['kind'] != null) 'kind': o['kind'],
          if (o['status'] != null) 'state': o['status'],
        });
      case 'requests show':
      case 'proposals show':
        return client.execute({'command': 'requests-show', 'id': id});
      case 'operations list':
        final result = await client.execute({
          'command': 'operations-list',
          ..._page(i),
          if (o['request'] != null) 'requestId': o['request'],
        });
        if (result['status'] != 'ok') return result;
        final records = await _intents.list();
        return {
          ...result,
          'localIntents': [
            for (final record
                in records
                    .where(
                      (r) =>
                          r.kind != 'proposal-check' &&
                          (o['request'] == null ||
                              r.payload['requestId'] == o['request']),
                    )
                    .skip(_integer(i, 'offset', 0, 1000000))
                    .take(_integer(i, 'limit', 1, 100)))
              record.summary,
          ],
        };
      case 'operations show':
        final result = await client.execute({
          'command': 'operations-show',
          'id': id,
        });
        if (result['status'] != 'not_found') return result;
        final record = await _intents.read(id!);
        return record == null
            ? result
            : {'status': 'ok', ...record.summary, 'serverRecord': 'not_found'};
      case 'operations retry':
        final record = await _intents.read(id!);
        if (record == null) return {'status': 'not_found', 'operationId': id};
        if (record.kind == 'access-request') {
          return _submitAccess(client, record);
        }
        if (record.kind == 'file-fetch') {
          return _fetchFile(client, record);
        }
        if (record.kind == 'fill-request' || record.kind == 'fill-run') {
          return _continueFill(record, recover: true);
        }
        if (record.kind == 'proposal-submit') {
          return _recoverProposal(client, record);
        }
        if (record.kind == 'reveal-request') {
          return _submitReveal(client, record);
        }
        if (record.kind == 'reveal-read') {
          return _revealReceipt(client, record);
        }
        if (record.kind == 'exec-request' || record.kind == 'exec-run') {
          return _continueProgram(client, record, recover: true);
        }
        // An execution record is never an instruction to type again. Remaining
        // adapters can recover their own immutable intent through this seam.
        return client.execute({'command': 'operations-show', 'id': id});
      case 'requests cancel':
        return client.execute({'command': 'cancel', 'requestId': id});
      case 'requests wait':
        final timeout = Duration(seconds: _integer(i, 'timeout', 0, 300));
        final elapsed = Stopwatch()..start();
        while (true) {
          final result = await client.execute({
            'command': 'requests-show',
            'id': id,
          });
          if (result['status'] != 'pending') return result;
          if (elapsed.elapsed >= timeout) {
            return {...result, 'waitTimedOut': true};
          }
          await Future<void>.delayed(
            Duration(
              milliseconds: (timeout - elapsed.elapsed).inMilliseconds.clamp(
                1,
                500,
              ),
            ),
          );
        }
      case 'proposals list':
        if (o['kind'] != null) {
          return client.execute({
            'command': 'requests-list',
            'kind': o['kind'],
            if (o['status'] != null) 'state': o['status'],
            ..._page(i),
          });
        }
        // A distinct server filter preserves pagination across proposal kinds.
        return client.execute({
          'command': 'proposals-list',
          if (o['status'] != null) 'state': o['status'],
          ..._page(i),
        });
      case 'access read':
        final request = _required(i, 'request');
        final claim = await client.execute({
          'command': 'claim',
          'requestId': request,
        });
        if (claim['status'] != 'ok') return claim;
        final fields = claim['fields'];
        if (fields is! List) return {'status': 'invalid_response'};
        if (!fields.any(
          (field) =>
              field is Map &&
              field['itemId'] == o['item'] &&
              field['fieldId'] == o['field'],
        )) {
          return {'status': 'scope_not_approved'};
        }
        return client.execute({
          'command': 'read',
          'requestId': request,
          'itemId': _required(i, 'item'),
          'fieldId': _required(i, 'field'),
        });
      case 'access request':
        final body = o['input'] == null
            ? {
                'fields': [
                  {
                    'itemId': _required(i, 'item'),
                    'fieldId': _required(i, 'field'),
                  },
                ],
              }
            : await _businessInput(i, 65536);
        final fields = body['fields'];
        if (_required(i, 'purpose').length > 2000) {
          throw const ChiyoUsageFailure('用途说明不能超过2000个字符。');
        }
        if (body.length != 1 ||
            fields is! List ||
            fields.isEmpty ||
            fields.length > 200 ||
            fields.any(
              (value) =>
                  value is! Map<String, dynamic> ||
                  value.length != 2 ||
                  value['itemId'] is! String ||
                  (value['itemId'] as String).isEmpty ||
                  (value['itemId'] as String).length > 200 ||
                  value['fieldId'] is! String ||
                  (value['fieldId'] as String).isEmpty ||
                  (value['fieldId'] as String).length > 200,
            )) {
          throw const ChiyoUsageFailure(
            '业务文件应只包含 fields，每项填写 itemId 和 fieldId。',
          );
        }
        final session = await _sessionInfo(client);
        final intent = await _intents.remember('access-request', {
          'command': 'request',
          'protocolVersion': 2,
          'purpose': _required(i, 'purpose'),
          'fields': fields,
          'agentName': session.agentName,
          'externalChatId': session.chatId,
          'submissionVersion': 1,
        }, operationId: o['operation'] as String?);
        return _submitAccess(client, intent);
      case 'files fetch':
        final intent = await _intents.remember('file-fetch', {
          'command': 'file-fetch',
          'protocolVersion': 2,
          'requestId': _required(i, 'request'),
          'itemId': _required(i, 'item'),
          'fieldId': _required(i, 'field'),
        }, operationId: o['operation'] as String?);
        return _fetchFile(client, intent);
      case 'files status':
        return client.execute({
          'command': 'file-status',
          if (o['operation'] != null) 'operationId': o['operation'],
          if (o['delivery'] != null) 'deliveryId': o['delivery'],
        });
      case 'files release':
        return client.execute({
          'command': 'file-release',
          'deliveryId': _required(i, 'delivery'),
        });
      case 'fill request':
        return _requestFill(i);
      case 'fill targets':
        final appId = _required(i, 'app');
        final response = await _batchClient.execute(_sessionSecret, {
          'command': 'native-targets',
          'appId': appId,
          if (o['window'] != null) 'windowId': o['window'],
        });
        if (response['status'] == 'ok' &&
            response['targets'] is List &&
            (response['targets'] as List).isEmpty &&
            isTerminalFillApp(appId)) {
          return {
            ...response,
            'hint':
                '未发现原生密码框：普通黑框终端（Terminal / PowerShell / Windows Terminal / iTerm2）请改用 chiyo ssh 或 chiyo exec；若所有自动通道均不可用且凭据为字符串密码，可向用户说明并询问是否申请 chiyo credentials reveal 读取原文（私钥文件不支持读取原文）。',
          };
        }
        return response;
      case 'fill run':
        return _runFill(i);
      case 'exec request':
        return _requestProgram(i, client);
      case 'exec run':
        return _runProgram(i, client);
      case 'exec output':
        return client.execute({
          'command': 'program-output',
          'operationId': _required(i, 'operation'),
          'cursor': _integer(i, 'cursor', 0, 2147483647),
          'limit': _integer(i, 'limit', 1, 16),
        });
      case 'proposals check':
      case 'proposals submit':
        return _proposal(i, client);
      case 'credentials reveal request':
        return _requestReveal(i, client);
      case 'credentials reveal read':
        return _readReveal(i, client);
      default:
        // New target and multi-credential semantics must be implemented by the
        // receiving service; never translate them to a broader old script plan.
        return {'status': 'unsupported_capability'};
    }
  }

  Future<Map<String, dynamic>> _businessInput(
    ChiyoInvocation i,
    int maxBytes,
  ) async {
    try {
      final path = _required(i, 'input');
      final text = await _read(
        path == '-' ? input : File(path).openRead(),
        maxBytes,
      );
      return decodeProtocolObject(text, maxBytes: maxBytes);
    } on ChiyoUsageFailure {
      rethrow;
    } on Object {
      throw const ChiyoUsageFailure('无法读取业务 JSON 文件，请检查文件和格式。');
    }
  }

  Future<Map<String, dynamic>> _fetchFile(
    AgentClient client,
    ChiyoIntent intent,
  ) async => {
    ...await client.execute({
      ...intent.payload,
      'operationId': intent.operationId,
    }),
    'operationId': intent.operationId,
  };

  Future<Map<String, dynamic>> _submitAccess(
    AgentClient client,
    ChiyoIntent intent,
  ) async {
    final original = await client.execute({
      'command': 'operations-show',
      'id': intent.operationId,
    });
    if (original['status'] == 'ok') {
      if (original['requestId'] is! String ||
          original['requestKind'] != 'access') {
        return {
          'status': 'operation_conflict',
          'operationId': intent.operationId,
        };
      }
    }
    if (!{'not_found', 'ok'}.contains(original['status'])) {
      return {...original, 'operationId': intent.operationId};
    }
    // The server also checks the stored content. A matching local ID cannot
    // hide different content submitted on another device.
    final response = await client.execute({
      ...intent.payload,
      'operationId': intent.operationId,
    });
    return {
      ...response,
      'operationId': intent.operationId,
      if (original['status'] == 'ok' &&
          {
            'pending',
            'approved',
            'denied',
            'expired',
            'revoked',
            'cancelled',
          }.contains(response['status']))
        'recovered': true,
    };
  }

  Future<ChiyoRunResult> _doctor(
    ChiyoInvocation i,
    AgentClient client,
  ) async {
    final session = await _sessionInfo(client);
    final capabilities = await client.execute({
      'command': 'capabilities',
    }, maintainDeviceState: false);
    if (capabilities['status'] != 'ok') return _protocol(capabilities, i);
    final checks = <String, Object?>{
      'status': 'ok',
      ...session.publicStatus,
      'appRunning': true,
      'sessionValid': true,
      'capabilities': capabilities['capabilities'],
      'targetChecked': false,
    };
    final batchSupported = (capabilities['capabilities'] as List? ?? [])
        .contains('credential-batches.v3');
    final nativeSupported = (capabilities['capabilities'] as List? ?? [])
        .contains('credential-native-fill.v2');
    final host = batchSupported
        ? await _batchClient.execute(null, {'command': 'capabilities'})
        : <String, dynamic>{'status': 'unsupported_capability'};
    final appAvailable = host['status'] == 'ok';
    final providers = host['providers'] as List? ?? [];
    checks['fill'] = {
      'supported': batchSupported,
      'appAvailable': appAvailable,
      'targetChecked': false,
      for (final via in ['ego', 'chrome', 'focus', 'native'])
        via: {
          'supported': batchSupported && (via != 'native' || nativeSupported),
          'available': appAvailable && providers.contains(via),
          'targetReady': null,
          'reason': !batchSupported || via == 'native' && !nativeSupported
              ? 'update_required'
              : !appAvailable
              ? 'matching_app_unavailable'
              : !providers.contains(via)
              ? 'provider_not_installed'
              : 'target_not_checked',
        },
    };
    if (i.options['via'] == 'chrome') {
      final browser = i.options['browser'] as String?;
      if (browser == null) {
        checks['chrome'] = {
          'supported': batchSupported,
          'available': false,
          'reason': batchSupported
              ? 'browser_address_required'
              : 'update_required',
        };
      } else {
        try {
          final pages = await ChromeBrowserFill(browser).pages();
          checks['chrome'] = {
            'supported': batchSupported,
            'available': appAvailable && providers.contains('chrome'),
            'browserConnected': true,
            'pageCount': (pages['pages'] as List).length,
            'targetReady': null,
            'reason': appAvailable
                ? 'target_not_checked'
                : 'matching_app_unavailable',
          };
        } on Object {
          checks['chrome'] = {
            'supported': batchSupported,
            'available': false,
            'reason': 'browser_unavailable',
          };
        }
      }
    }
    return _success(checks, i);
  }

  Map<String, int> _page(ChiyoInvocation i) => {
    'offset': _integer(i, 'offset', 0, 1000000),
    'limit': _integer(i, 'limit', 1, 100),
  };
  int _integer(ChiyoInvocation i, String key, int min, int max) {
    final value = int.tryParse(i.options[key] as String? ?? '');
    if (value == null || value < min || value > max) {
      throw ChiyoUsageFailure('--$key 必须是 $min–$max 的整数。');
    }
    return value;
  }

  String _required(ChiyoInvocation i, String key) {
    final value = i.options[key] as String?;
    if (value == null || value.trim().isEmpty) {
      throw ChiyoUsageFailure('缺少 --$key；请查看此命令的 --help。');
    }
    return value;
  }

  Future<String> _read(Stream<List<int>> stream, int maxBytes) async {
    final bytes = <int>[];
    await for (final chunk in stream.timeout(const Duration(seconds: 10))) {
      if (bytes.length + chunk.length > maxBytes) {
        throw const ChiyoUsageFailure('输入内容超过此命令允许的大小。');
      }
      bytes.addAll(chunk);
    }
    return utf8.decode(bytes);
  }

  ChiyoRunResult _success(Map<String, Object?> data, ChiyoInvocation i) =>
      ChiyoRunResult(
        {'schemaVersion': 1, 'ok': true, 'data': data},
        0,
        json: i.json,
      );
  ChiyoRunResult _failure(
    String code,
    String message,
    int exit,
    bool json, {
    Map<String, Object?>? data,
  }) => ChiyoRunResult(
    {
      'schemaVersion': 1,
      'ok': false,
      'error': {'code': code, 'message': message},
      'data': ?data,
    },
    exit,
    json: json,
  );

  ChiyoRunResult _protocol(
    Map<String, dynamic> data,
    ChiyoInvocation i, {
    bool executing = false,
  }) {
    final status = data['status'] as String? ?? 'invalid_response';
    // A successful record query can carry a stored execution error. Keep that
    // fact in data without treating it as a failure of this query or recovery.
    final querySucceeded =
        status == 'ok' &&
        {
          'requests list',
          'requests show',
          'proposals list',
          'proposals show',
          'operations list',
          'operations show',
          'operations retry',
          'files status',
        }.contains(i.path);
    final unknownExecution =
        executing &&
        status == 'ok' &&
        (data['fillState'] ?? data['executionState']) == 'unknown';
    final code = querySucceeded || unknownExecution
        ? status
        : data['errorCode'] as String? ?? status;
    final int? failure = switch (code) {
      'unsupported_capability' ||
      'unsupported_protocol' ||
      'browser_unavailable' ||
      'session_unavailable' ||
      'unsupported_platform' ||
      'unsupported_tool_version' when status != 'ok' => 3,
      'target_unavailable' || 'destination_changed' when status != 'ok' => 5,
      'operation_conflict' ||
      'credential_version_changed' ||
      'template_changed' => 8,
      'request_pending' ||
      'request_denied' ||
      'grant_expired' ||
      'grant_revoked' ||
      'credential_disabled' ||
      'credential_deleted' ||
      'scope_not_approved' => 4,
      'not_authorized' || 'session_ended' => 4,
      'field_removed' => 8,
      'delivery_unknown' => 7,
      'access_denied' => 3,
      'receiver_not_ready' => 3,
      'delivery_io_failed' || 'attachment_integrity_failed' => 5,
      _ => switch (status) {
        'service_unavailable' ||
        'connection_unavailable' ||
        'server_changed' ||
        'association_unavailable' ||
        'session_required' ||
        'unsupported_capability' => 3,
        'unauthorized' => code == 'scope_not_approved' ? 4 : 3,
        'invalid_request' ||
        'invalid_query' ||
        'invalid_type' ||
        'invalid_cursor' ||
        'invalid_submission_metadata' ||
        'source_required' ||
        'validation_failed' ||
        'invalid_response' => 2,
        'operation_conflict' ||
        'template_changed' ||
        'source_changed' ||
        'check_changed' ||
        'proposal_conflict' ||
        'credential_version_changed' => 8,
        'conflict' =>
          {
                'execution_unknown',
                'fill_unknown',
                'fill_needs_attention',
              }.contains(code)
              ? 7
              : 8,
        'request_unknown' || 'operation_unknown' || 'session_lost' => 7,
        'stale_run' || 'stale_receiver' || 'session_closed' => 8,
        'busy' || 'input_backpressure' when i.path.startsWith('ssh ') => 6,
        'input_limit' when i.path.startsWith('ssh ') => 2,
        'request_denied' || 'scope_not_approved' || 'grant_expired' => 4,
        _ =>
          status.startsWith('invalid_')
              ? 2
              : status.startsWith('unsupported_')
              ? 3
              : null,
      },
    };
    if (failure != null) {
      final viaOption = i.options.options.contains('via')
          ? i.options['via'] as String?
          : null;
      final appOption = i.options.options.contains('app')
          ? i.options['app'] as String?
          : null;
      final guidance = chiyoProtocolFailureGuidance(
        commandPath: i.path,
        code: code,
        exitCode: failure,
        data: data,
        viaOption: viaOption,
        appOption: appOption,
      );
      return _failure(
        code,
        chiyoProtocolFailureMessage(
          commandPath: i.path,
          code: code,
          exitCode: failure,
          data: data,
          viaOption: viaOption,
          appOption: appOption,
        ),
        failure,
        i.json,
        data: guidance.isEmpty ? data : {...data, ...guidance},
      );
    }
    if (data['waitTimedOut'] == true) {
      return _failure(
        'wait_timeout',
        '本次等待已结束，原申请仍保留；稍后可继续查询。',
        6,
        i.json,
        data: data,
      );
    }
    if (executing) {
      if ((i.path, data['delivery']) case ('files fetch', final Map delivery)) {
        final state = delivery['state'];
        if (state == 'unknown') {
          return _failure(
            'delivery_unknown',
            '原附件交付结果尚未确认，请查询原操作。',
            7,
            i.json,
            data: data,
          );
        }
        if ({
          'released',
          'expired',
          'failed',
          'cleanup_pending',
        }.contains(state)) {
          return _failure(
            'delivery_unavailable',
            '原附件副本已不可用，请查看交付记录；本次没有重新领取。',
            5,
            i.json,
            data: data,
          );
        }
      }
      if ({
        'denied',
        'expired',
        'revoked',
        'cancelled',
        'ended',
      }.contains(status)) {
        return _failure(code, '本次使用没有有效批准，请查看原申请。', 4, i.json, data: data);
      }
      final state = data['fillState'] ?? data['executionState'] ?? status;
      if (state == 'unknown' || state == 'request_unknown') {
        return _failure(
          'execution_unknown',
          '结果尚无法确认，请查询原操作；不要重新执行。',
          7,
          i.json,
          data: data,
        );
      }
      if ({
            'failed',
            'refused',
            'not_started',
            'partial',
            'start_failed',
            'prepare_failed',
          }.contains(state) ||
          state == 'exited' && data['exitCode'] != 0) {
        final message = i.path == 'fill run'
            ? '本次填写未完成，请查看原操作记录；若目标确实无法自动填写且凭据为字符串密码，可向用户说明原因并询问是否申请 chiyo credentials reveal 读取原文（私钥文件不支持读取原文）。'
            : i.path == 'exec run'
            ? '本次程序执行未完成，请查看原操作记录和命令输出；若自动注入确实不可行且凭据为字符串类型，可向用户说明原因并询问是否申请 chiyo credentials reveal 读取原文（私钥文件不支持读取原文）。'
            : '本次执行未完成，请查看原操作记录。';
        final enriched = i.path == 'fill run'
            ? {
                ...data,
                'revealEligible': true,
                'hint': '请先核对原操作记录；若自动填表确实不可行，可询问用户是否申请 chiyo credentials reveal 读取字符串密码。',
              }
            : i.path == 'exec run'
            ? {
                ...data,
                'hint': '请先核对原操作记录与命令输出；若自动注入不可行且凭据为字符串类型，可询问用户是否申请 chiyo credentials reveal（私钥文件不支持读取原文）。',
              }
            : data;
        return _failure(code, message, 5, i.json, data: enriched);
      }
    }
    if (!{
      'ok',
      if (i.path.startsWith('ssh ')) ...[
        'ready',
        'delivered',
        'duplicate',
        'sent',
        'draining',
        'closed',
      ],
      'accepted',
      'pending',
      'approved',
      'partially_approved',
      'denied',
      'expired',
      'revoked',
      'cancelled',
      'ended',
      'not_found',
      'active',
      'proposed',
      'confirmed',
      'conflicted',
      'completed',
      'rejected',
      'approved_awaiting_admission',
      'approvedAwaitingAdmission',
    }.contains(status)) {
      return _failure(
        'invalid_response',
        '软件返回了无法识别的结果，请检查运行版本。',
        3,
        i.json,
        data: data,
      );
    }
    return _success(data, i);
  }
}

/// Identifies common plain-text terminal emulators that do not expose a native
/// OS password input control for `chiyo fill`.
bool isTerminalFillApp(String? appId) {
  if (appId == null || appId.trim().isEmpty) return false;
  final normalized = appId.trim().toLowerCase().replaceAll('\\', '/');
  final basename = normalized.split('/').last;
  const terminalBundleIds = {
    'com.apple.terminal',
    'com.googlecode.iterm2',
    'dev.warp.warp-stable',
    'com.github.wez.wezterm',
    'org.alacritty',
    'io.alacritty',
    'net.kovidgoyal.kitty',
    'com.mitchellh.ghostty',
    'co.zeit.hyper',
  };
  if (terminalBundleIds.contains(normalized)) return true;
  const terminalExecutables = {
    'wt.exe',
    'windowsterminal.exe',
    'cmd.exe',
    'powershell.exe',
    'pwsh.exe',
    'conhost.exe',
    'mintty.exe',
    'wezterm-gui.exe',
    'alacritty.exe',
    'warp.exe',
    'tabby.exe',
    'hyper.exe',
    'terminal',
    'iterm2',
  };
  return terminalExecutables.contains(basename);
}

/// Returns structured next-step guidance (`revealEligible` and `hint`) for
/// constrained/failed credential flows without mutating protocol status codes.
Map<String, Object?> chiyoProtocolFailureGuidance({
  required String commandPath,
  required String code,
  required int exitCode,
  Map<String, dynamic> data = const {},
  String? viaOption,
  String? appOption,
}) {
  if (commandPath == 'credentials reveal request' &&
      code == 'invalid_reference') {
    return const {
      'revealEligible': false,
      'hint':
          '仅已勾选「允许 AI 发现并申请使用」的字符串凭据支持高门槛原文读取；文件类型凭据（如 SSH 私钥）请改用 chiyo ssh --auth publickey 或 chiyo exec --via file。',
    };
  }
  if (commandPath.startsWith('fill ')) {
    if (code == 'unsupported_target') {
      return {
        'revealEligible': true,
        'hint': isTerminalFillApp(appOption)
            ? '普通黑框终端请改用 chiyo ssh 或 chiyo exec；若所有自动通道均不可用，可询问用户是否申请 chiyo credentials reveal 读取字符串密码。'
            : '仅支持标准原生密码输入框（黑框终端改用 chiyo ssh/exec，网页改用 --via chrome/ego）；若自动路径均不可行，可询问用户是否申请 chiyo credentials reveal 读取字符串密码。',
      };
    }
    if (code == 'access_denied') {
      return const {
        'revealEligible': true,
        'hint':
            '请在 macOS「系统设置 → 隐私与安全性 → 辅助功能」或 Windows 权限设置及 App「设置 → 凭据填写」中授权后重试；若无法授权，可询问用户是否申请 chiyo credentials reveal 读取字符串密码。',
      };
    }
    if (code == 'browser_unavailable' || code == 'input_rejected') {
      return const {
        'revealEligible': true,
        'hint':
            '若重试仍失败且无其他自动通道，可向用户说明原因并询问是否申请 chiyo credentials reveal 读取字符串密码。',
      };
    }
  }
  if (commandPath == 'ssh open' && exitCode == 7) {
    final cause = data['cause'];
    final isPublicKey = data['authentication'] == 'publickey';
    if (cause == 'ssh_login_challenge_repeated' ||
        cause == 'ssh_login_challenge_unsupported' ||
        cause == 'remote_capability_unavailable') {
      return isPublicKey
          ? const {
              'revealEligible': false,
              'hint':
                  '私钥（文件类型凭据）不支持读取原文；请确认私钥无口令、远端 authorized_keys 配置正确，或尝试 chiyo exec --via file 配合 ssh -i。',
            }
          : const {
              'revealEligible': true,
              'hint':
                  '当前 SSH 自动密码通道受阻；可向用户说明原因并询问是否发起 chiyo credentials reveal request 高门槛审批读取密码原文。',
            };
    }
  }
  if (commandPath == 'ssh run' &&
      code == 'invalid_command' &&
      data['reason'] == 'sudo_compound_command') {
    return const {
      'hint':
          '带 --sudo-request 时 --command 只支持单条待提权命令，不能包含未加引号的 &&、||、;、| 或重定向；请先用普通 chiyo ssh run 切目录，再单独执行单条提权命令（或使用 sudo sh -c \'...\'）。',
    };
  }
  return const {};
}

/// Formats actionable Chinese guidance for protocol failures; shared by
/// [ChiyoCli] and unit tests.
String chiyoProtocolFailureMessage({
  required String commandPath,
  required String code,
  required int exitCode,
  Map<String, dynamic> data = const {},
  String? viaOption,
  String? appOption,
}) {
  final isPublicKey = data['authentication'] == 'publickey';
  return switch (exitCode) {
    2 when commandPath == 'credentials reveal request' && code == 'invalid_reference' =>
      '该凭据不支持读取原文（仅已勾选「允许 AI 发现并申请使用」的字符串凭据支持高门槛原文读取；文件类型凭据如 SSH 私钥不允许读取原文，请改用 chiyo ssh --auth publickey 或 chiyo exec --via file）。',
    2 when code == 'unsupported_target' && commandPath.startsWith('fill ') =>
      isTerminalFillApp(appOption)
          ? '普通命令行终端（Terminal / PowerShell / Windows Terminal / iTerm2 等）没有系统原生密码框，不能用 chiyo fill 填写。请改用 chiyo ssh（远程 SSH 登录与 sudo）或 chiyo exec（本地命令行工具）；若所有自动通道均不可用且凭据为字符串密码，可向用户说明原因并询问是否申请 chiyo credentials reveal 读取原文（私钥文件不支持读取原文）。'
          : viaOption == 'focus'
          ? '当前前台窗口没有可识别的系统原生密码输入框（普通黑框终端请改用 chiyo ssh 或 chiyo exec，网页请改用 --via chrome / ego）。若所有自动通道均不可用且凭据为字符串密码，可向用户说明原因并询问是否申请 chiyo credentials reveal 读取原文（私钥文件不支持读取原文）。'
          : '这个控件暂不支持后台填写（仅支持标准原生密码输入框；普通黑框终端请改用 chiyo ssh 或 chiyo exec，网页请改用 --via chrome / ego）。若所有自动通道均不可用且凭据为字符串密码，可向用户说明原因并询问是否申请 chiyo credentials reveal 读取原文（私钥文件不支持读取原文）。',
    2 when code == 'desktop_locked' && commandPath.startsWith('fill ') =>
      '当前桌面处于锁屏状态，无法执行凭据填写；请解锁桌面后重试。',
    2
        when {'focus_changed', 'application_changed'}.contains(code) &&
            commandPath.startsWith('fill ') =>
      '前台窗口或密码框焦点已变化，已安全中止填写；请重新确认目标密码框后再试。',
    2 when code == 'modifier_active' && commandPath.startsWith('fill ') =>
      '检测到修饰键正被按下，已安全中止填写；请松开按键后重试。',
    2 when code == 'input_rejected' && commandPath.startsWith('fill ') =>
      '该控件拒绝了本次填写。若重试仍失败且没有其他自动通道可用，对于字符串密码凭据可向用户说明原因并询问是否申请 chiyo credentials reveal 读取原文（私钥文件不支持读取原文）。',
    2 when commandPath == 'ssh run' &&
        code == 'invalid_command' &&
        data['reason'] == 'sudo_compound_command' =>
      '带 --sudo-request 时 --command 只支持单条待提权命令，不能包含未加引号的 &&、||、;、| 或重定向。同一会话会自动保留目录与环境变量，请先普通 chiyo ssh run 切目录或准备文件，再单独执行单条提权命令（确需多步提权请改用 sudo sh -c \'...\'）。',
    2 => '内容或参数未通过检查；请查看返回的字段说明。',
    3 when code == 'unsupported_platform' =>
      '当前操作系统暂不支持本机凭据执行宿主（当前支持 Windows 与 macOS）。',
    3 when code == 'access_denied' =>
      '系统未允许访问填写目标（macOS 请在「系统设置 → 隐私与安全性 → 辅助功能」开启知予权限；Windows 请检查目标窗口是否处于更高权限）。请先在 App「设置 → 凭据填写」检查系统权限后重试；若无法授权且凭据为字符串密码，可向用户说明并询问是否申请 chiyo credentials reveal 读取原文。',
    3 when code == 'browser_unavailable' =>
      '指定浏览器不可用；请检查浏览器控制入口、实例和页面，再重新检查目标。若自动填表确实不可行且凭据为字符串密码，可询问用户是否申请 chiyo credentials reveal 读取原文。',
    3 when code == 'receiver_not_ready' && commandPath.startsWith('ssh ') =>
      '尚未配置受信任的 SSH 主机公钥清单。请在知予桌面 App 的「设置 → 插件 → 服务器 → SSH 主机信任」中导入或粘贴主机公钥，或开启「同时信任本机连过的 SSH 服务器」开关后再重试。',
    3 => '当前聊天、连接或所需能力不可用；请检查连接和软件版本。',
    4 => '本次操作没有有效批准；请查看原申请状态。',
    5
        when commandPath.startsWith('fill ') &&
            {'target_unavailable', 'destination_changed'}.contains(code) =>
      '原来的输入框已失效，请重新选择并申请。',
    5 => '本次交付未完成，请查看原操作和清理状态。',
    8 => '内容或版本已变化；请核对原记录，不要直接重复提交。',
    7
        when commandPath == 'ssh open' &&
            data['cause'] == 'ssh_login_challenge_repeated' =>
      isPublicKey
          ? 'SSH 私钥登录遇到二次验证或多次交互问答，已安全拒答。私钥为文件类型凭据，不支持通过 credentials reveal 读取原文；请检查服务器认证策略或由人工在客户端完成验证。'
          : 'SSH 登录需要二次验证或多次交互问答（如 2FA 验证码或改密），已安全拒答且未继续发送密码。若需改用兜底方式，可向用户说明原因并询问是否申请 chiyo credentials reveal 读取密码原文（私钥文件不支持读取原文）。',
    7
        when commandPath == 'ssh open' &&
            data['cause'] == 'ssh_login_challenge_unsupported' =>
      isPublicKey
          ? 'SSH 私钥登录遇到私钥口令或额外交互提示，已安全拒答。请确认保存的是无口令私钥，或尝试 chiyo exec --via file；私钥为文件类型凭据，不支持通过 credentials reveal 读取原文。'
          : 'SSH 登录遇到非标准密码提示（如验证码、私钥口令或改密），需要人工交互；已安全拒答且未发送密码。若所有自动通道均不可用，可向用户说明原因并询问是否申请 chiyo credentials reveal 读取密码原文（私钥文件不支持读取原文）。',
    7
        when commandPath == 'ssh open' &&
            data['cause'] == 'remote_capability_unavailable' =>
      isPublicKey
          ? 'SSH 私钥会话握手未就绪（可能因网络断开、私钥被拒或私钥带口令）。请先核对主机、端口、用户名、远端 authorized_keys 与无口令私钥，也可尝试单次 chiyo exec --via file；私钥为文件类型凭据，不支持读取原文。'
          : 'SSH 会话握手未就绪（可能因网络断开、认证失败或目标拒绝连接）。请先核对主机、端口、用户名与凭据；若所有自动通道均不可用且凭据为字符串密码，可向用户说明原因并询问是否申请 chiyo credentials reveal 读取原文（私钥文件不支持读取原文）。',
    7 when commandPath == 'ssh open' && data['cause'] == 'ssh_host_unknown' =>
      '未在受信任主机清单中找到目标服务器${data['host'] != null ? ' ${data['host']}${data['port'] != null ? ':${data['port']}' : ''}' : ''} 的主机公钥（unknown host）。请在知予桌面 App 的「服务器详情 → 主机身份」或「设置 → 插件 → 服务器 → SSH 主机信任」中粘贴/导入该主机公钥，或开启「同时信任本机连过的 SSH 服务器」开关后重试。',
    7 when commandPath == 'ssh open' && data['cause'] == 'ssh_host_key_changed' =>
      '目标服务器${data['host'] != null ? ' ${data['host']}${data['port'] != null ? ':${data['port']}' : ''}' : ''} 的主机公钥与受信任记录不一致（或已被撤销），已拦截连接以防冒充。请先通过可信渠道核实主机指纹，确认无误后再在知予桌面 App 更新受信任主机清单。',
    7 => '结果尚未确认，请查询原操作，不要重新提交或执行。',
    _ => '本次操作未完成。',
  };
}
