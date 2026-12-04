import 'dart:convert';
import 'dart:io';
import 'package:info_cli/chiyo_cli.dart';
import 'package:info_cli/chiyo_command_line.dart';
import 'package:info_core/agent_server.dart';
import 'package:info_core/info_core.dart';
import 'package:info_remote/app_endpoint.dart';
import 'package:test/test.dart';
import '../../info_core/test/fixtures/ssh_session_fixture.dart'
    show knownHostBytes;

void main() {
  test(
    'opaque positional IDs beginning with a hyphen preserve their identity and trailing options',
    () {
      final grammar = ChiyoCommandLine();
      for (final id in ['-${'A' * 42}=', '--${'A' * 41}', '---${'A' * 40}=']) {
        for (final path in [
          ['requests', 'show'],
          ['requests', 'wait'],
          ['requests', 'cancel'],
          ['proposals', 'show'],
        ]) {
          final parsed = grammar.parse([
            '--session',
            id,
            ...path,
            id,
            if (path.last == 'wait') ...['--timeout', '0'],
            '--json',
          ]);
          expect(parsed.options.rest, [id]);
          expect(parsed.root['session'], id);
          expect(parsed.json, true);
          if (path.last == 'wait') expect(parsed.options['timeout'], '0');
        }
        expect(grammar.parse(['requests', 'show', '--', id]).options.rest, [
          id,
        ]);
      }
    },
  );

  test('all help levels work with no session, files, App or stdin', () async {
    final neverRead = Stream<List<int>>.error(
      StateError('stdin must not be read'),
    );
    for (final args in [
      <String>[],
      ['--help'],
      ['fill', '--help'],
      ['fill', 'request', '--help'],
      ['fill', 'targets', '--help'],
      ['exec', 'request', '--help'],
      ['requests', 'wait', '--help'],
      ['templates', 'examples', '--help'],
      ['chat', 'start', '--help'],
    ]) {
      final result = await ChiyoCli(
        environment: {
          'CHIYO_SESSION_TOKEN': 'secret-session-token-do-not-echo',
          'CHIYO_CONNECTION_DIRECTORY': '/missing/endpoint',
        },
        input: neverRead,
      ).run(args);
      expect(result.exitCode, 0);
      expect(result.help, contains('用法：chiyo'));
      expect(result.render(), isNot(contains('secret-session-token-do-not-echo')));
      expect(result.render(), isNot(contains('/missing/endpoint')));
    }
    final json = await ChiyoCli(
      environment: {},
    ).run(['fill', 'request', '--help', '--json']);
    expect(json.output['schemaVersion'], 1);
    expect((json.output['data'] as Map)['help'], contains('--selector'));
    final outputHelp = await ChiyoCli(
      environment: {},
    ).run(['exec', 'output', '--help']);
    expect(outputHelp.help, contains('必填，原程序执行的操作编号'));
    expect(outputHelp.help, isNot(contains('省略则自动生成')));
    final invalid = await ChiyoCli(
      environment: {},
    ).run(['fill', '--SECRET-DO-NOT-ECHO', '--json']);
    expect(invalid.exitCode, 2);
    expect(invalid.render(), isNot(contains('SECRET-DO-NOT-ECHO')));
    for (final args in [
      ['fill', 'request'],
      ['fill', 'run'],
      [
        'fill',
        'request',
        '--credential',
        'cred',
        '--purpose',
        'login',
        '--via',
        'focus',
        '--url',
        'https://example.test',
      ],
      ['requests', 'wait', 'request-id', '--timeout', '-1'],
      ['proposals', 'check'],
    ]) {
      final result = await ChiyoCli(environment: {}).run([...args, '--json']);
      expect(result.exitCode, 2);
    }
  });

  test(
    'reports app_not_running when Chiyo App is absent or its endpoint is dead',
    () async {
      final root = await Directory.systemTemp.createTemp('chiyo-no-app-');
      addTearDown(() => root.delete(recursive: true));
      final env = {
        'CHIYO_CONNECTION_DIRECTORY': '${root.path}/endpoint',
        'CHIYO_STATE_DIR': '${root.path}/state',
      };
      final missing = await ChiyoCli(environment: env).run([
        'chat',
        'start',
        '--agent',
        'Trial Agent',
        '--label',
        'No app running',
        '--json',
      ]);
      expect(missing.exitCode, 3, reason: missing.render());
      expect((missing.output['error'] as Map)['code'], 'app_not_running');

      final probe = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final deadPort = probe.port;
      await probe.close(force: true);
      await AppEndpointStore('${root.path}/endpoint').publish(
        AppEndpoint(
          port: deadPort,
          pid: pid,
          token: '${'A' * 22}.${'B' * 43}',
          libraryId: 'dead-library-123456',
        ),
      );
      final dead = await ChiyoCli(environment: env).run([
        'chat',
        'start',
        '--agent',
        'Trial Agent',
        '--label',
        'Dead app',
        '--json',
      ]);
      expect(dead.exitCode, 3, reason: dead.render());
      expect((dead.output['error'] as Map)['code'], 'app_not_running');
      final contextFiles = await root
          .list(recursive: true)
          .where((entity) => entity.path.endsWith('context.json'))
          .toList();
      expect(contextFiles, isEmpty);
    },
  );

  group('unified CLI over an authenticated local service', () {
    late Directory root;
    late InformationService service;
    late MemoryInformationRepository repository;
    late AgentServer server;
    late Map<String, String> baseEnv;
    late String sessionToken;
    late String appToken;
    late String libraryId;
    Future<ChiyoRunResult> call(List<String> args) => ChiyoCli(
      environment: {...baseEnv, 'CHIYO_SESSION_TOKEN': sessionToken},
    ).run([...args, '--json']);

    setUp(() async {
      root = await Directory.systemTemp.createTemp('chiyo-cli-');
      repository = MemoryInformationRepository([
        InformationItem('demo-server', 'Synthetic server', '', 1, [
          const InformationField('host', 'Host', '', 'synthetic.invalid', 1),
        ]),
      ]);
      service = InformationService(repository: repository);
      appToken = '${'A' * 22}.${'B' * 43}';
      libraryId = 'synthetic-library-1234';
      server = await AgentServer.start(
        service.agent,
        port: 0,
        connectionToken: appToken,
        libraryId: libraryId,
      );
      await AppEndpointStore('${root.path}/endpoint').publish(
        AppEndpoint(
          port: server.port,
          pid: pid,
          token: appToken,
          libraryId: libraryId,
        ),
      );
      baseEnv = {
        'CHIYO_CONNECTION_DIRECTORY': '${root.path}/endpoint',
        'CHIYO_STATE_DIR': '${root.path}/state',
      };
      final opened = await ChiyoCli(environment: baseEnv).run([
        'chat',
        'start',
        '--agent',
        'Independent Agent',
        '--id',
        'current-chat',
        '--label',
        'CLI trial',
        '--json',
      ]);
      expect(opened.exitCode, 0, reason: opened.render());
      final data = opened.output['data'] as Map;
      sessionToken = data['sessionToken'] as String;
      expect(sessionToken, isNotEmpty);
      expect(data['chatId'], 'current-chat');
      expect(data['agentName'], 'Independent Agent');
      expect(data['mode'], 'local');
      expect(data['approvalLocation'], 'local-app');
      expect(opened.render(), isNot(contains(appToken)));
      final contextFiles = await root
          .list(recursive: true)
          .where((entity) => entity.path.endsWith('context.json'))
          .toList();
      expect(contextFiles, isEmpty);
    });
    tearDown(() async {
      await server.close();
      await service.close();
      await root.delete(recursive: true);
    });

    test(
      'SSH template submits separate display fields and rejects mixed input',
      () async {
        final serverPort = server.port;
        await server.close();
        server = await AgentServer.start(
          service.agent,
          port: serverPort,
          connectionToken: appToken,
          libraryId: libraryId,
          enableCredentialBatches: true,
        );
        await service.owner.configureSshKnownHosts(
          'Synthetic trust',
          knownHostBytes(),
        );
        var credential = await service.owner.createStringCredential(
          name: '测试 SSH 密码',
          publicPurpose: '',
          secret: 'SYNTHETIC_LOGIN_ONLY',
        );
        credential = await service.owner.updateCredentialMetadata(
          credential.id,
          credential.revision,
          name: credential.name,
          publicPurpose: '',
          privateNote: '',
          suggestedBinding: 'password',
          discoverable: true,
        );
        final template = await call(['ssh', 'template']);
        final business = Map<String, dynamic>.from(
          (template.output['data'] as Map)['template'] as Map,
        );
        business.addAll({
          'title': '检查测试服务器',
          'summary': '连接测试服务器，查询任务状态。',
          'credentialId': credential.id,
        });
        business['target'] = <String, dynamic>{
          ...Map<String, dynamic>.from(business['target'] as Map),
          'host': 'test.beichen.example',
          'port': 2222,
        };
        final file = File('${root.path}/ssh-request.json');
        await file.writeAsString(jsonEncode(business));
        final mixed = await call([
          'ssh',
          'request',
          '--input',
          file.path,
          '--title',
          '其他标题',
        ]);
        expect(mixed.exitCode, 2);
        expect(service.owner.credentialBatches, isEmpty);
        final result = await call([
          'ssh',
          'request',
          '--input',
          file.path,
          '--operation',
          'structured-ssh',
        ]);
        expect(result.exitCode, 0, reason: result.render());
        final request = service.owner.credentialBatches.single;
        expect(request.title, '检查测试服务器');
        expect(request.summary, '连接测试服务器，查询任务状态。');
        expect(
          request.items.single.destination.ssh!.host,
          'test.beichen.example',
        );
        expect(request.items.single.destination.ssh!.port, 2222);
        expect(request.items.single.destination.ssh!.validity, 'session');
        expect(result.render(), isNot(contains('SYNTHETIC_LOGIN_ONLY')));
        expect(request.decisions, isEmpty);
      },
    );

    test(
      'an unavailable program capability is a connection/capability failure, not invalid user input',
      () async {
        final result = await call([
          'exec',
          'output',
          '--operation',
          'not-started',
        ]);
        expect(result.exitCode, 3, reason: result.render());
        expect(
          (result.output['error'] as Map)['code'],
          'unsupported_capability',
        );
        expect(repository.credentialProgramOperations, isEmpty);
      },
    );

    test(
      'queries own requests, preserves wait semantics and finds lost submit IDs',
      () async {
        final created = await call([
          'access',
          'request',
          '--item',
          'demo-server',
          '--field',
          'host',
          '--purpose',
          'read host',
          '--operation',
          'recover-submit',
        ]);
        expect(created.exitCode, 0, reason: created.render());
        final requestId = (created.output['data'] as Map)['requestId'] as String;
        final stranger = service.agent.openSession('CLI trial');
        final other = service.agent.request(stranger, 'other chat', [
          const FieldRef('demo-server', 'host'),
        ]);
        final list = await call([
          'requests',
          'list',
          '--status',
          'pending',
          '--limit',
          '1',
        ]);
        expect(list.exitCode, 0);
        final rows = (list.output['data'] as Map)['records'] as List;
        expect(rows.single['id'], requestId);
        expect(list.render(), isNot(contains(other.id)));
        final wait = await call([
          'requests',
          'wait',
          requestId,
          '--timeout',
          '0',
        ]);
        expect(wait.exitCode, 6, reason: wait.render());
        expect(
          service.owner.requests.singleWhere((r) => r.id == requestId).state,
          AccessRequestState.pending,
        );
        final operations = await call([
          'operations',
          'list',
          '--request',
          requestId,
        ]);
        expect(
          ((operations.output['data'] as Map)['records'] as List).single['id'],
          'recover-submit',
        );
        service.owner.deny(requestId);
        final denied = await call(['requests', 'show', requestId]);
        expect(denied.exitCode, 0);
        expect(denied.output['ok'], true);
        expect((denied.output['data'] as Map)['status'], 'denied');
        final operation = await call(['operations', 'show', 'recover-submit']);
        expect((operation.output['data'] as Map)['requestStatus'], 'denied');
        expect((await call(['requests', 'show', other.id])).output['data'], {
          'status': 'not_found',
        });
      },
    );

    test(
      'sessionToken drives chat lifecycle and zero context.json files are written',
      () async {
        final status = await ChiyoCli(environment: baseEnv).run([
          '--session',
          sessionToken,
          'connection',
          'show',
          '--json',
        ]);
        expect(status.exitCode, 0, reason: status.render());
        expect((status.output['data'] as Map)['mode'], 'local');

        final shown = await call(['chat', 'show']);
        expect(shown.exitCode, 0, reason: shown.render());
        expect((shown.output['data'] as Map)['chatId'], 'current-chat');
        expect((shown.output['data'] as Map)['agentName'], 'Independent Agent');

        final catalog = await call(['catalog', 'list']);
        expect(catalog.exitCode, 0, reason: catalog.render());

        final missing = await ChiyoCli(
          environment: baseEnv,
        ).run(['requests', 'list', '--json']);
        expect(missing.exitCode, 3);
        expect((missing.output['error'] as Map)['code'], 'session_required');

        final ended = await call(['chat', 'end']);
        expect(ended.exitCode, 0, reason: ended.render());
        expect((await call(['connection', 'show'])).exitCode, 3);

        final contextFiles = await root
            .list(recursive: true)
            .where((entity) => entity.path.endsWith('context.json'))
            .toList();
        expect(contextFiles, isEmpty);
      },
    );

    test(
      'access flags and business stdin persist before send and recover the original request without renewal',
      () async {
        final args = [
          'access',
          'request',
          '--item',
          'demo-server',
          '--field',
          'host',
          '--purpose',
          'Check the synthetic host',
          '--operation',
          'public-access',
        ];
        final created = await call(args);
        expect(created.exitCode, 0, reason: created.render());
        final data = created.output['data'] as Map;
        expect(data['operationId'], 'public-access');
        final id = data['requestId'] as String;
        expect(service.owner.requests, hasLength(1));
        final request = service.owner.requests.single;
        final duplicate = await call(args);
        expect((duplicate.output['data'] as Map)['requestId'], id);
        expect(service.owner.requests, hasLength(1));
        expect(
          service.owner.requests.single.requestExpiresAt,
          request.requestExpiresAt,
        );
        final changed = await call([
          ...args.take(args.length - 2),
          '--operation',
          'public-access',
          '--purpose',
          'Changed purpose',
        ]);
        expect(changed.exitCode, 8);
        final recovered = await call(['operations', 'retry', 'public-access']);
        expect(recovered.exitCode, 0);
        expect((recovered.output['data'] as Map)['requestId'], id);
        final listed = await call(['operations', 'list']);
        expect(
          ((listed.output['data'] as Map)['localIntents'] as List)
              .single['operationId'],
          'public-access',
        );
        final stdinRequest =
            await ChiyoCli(
              environment: {...baseEnv, 'CHIYO_SESSION_TOKEN': sessionToken},
              input: Stream.value(
                utf8.encode(
                  jsonEncode({
                    'fields': [
                      {'itemId': 'demo-server', 'fieldId': 'host'},
                    ],
                  }),
                ),
              ),
            ).run([
              'access',
              'request',
              '--input',
              '-',
              '--purpose',
              'A separate intent',
              '--json',
            ]);
        expect(stdinRequest.exitCode, 0);
        expect(
          (stdinRequest.output['data'] as Map)['operationId'],
          isNot('public-access'),
        );
        expect(service.owner.requests, hasLength(2));
        final invalid =
            await ChiyoCli(
              environment: {...baseEnv, 'CHIYO_SESSION_TOKEN': sessionToken},
              input: Stream.value(
                utf8.encode('{"fields":[],"password":"SYNTHETIC-NO-ECHO"}'),
              ),
            ).run([
              'access',
              'request',
              '--input',
              '-',
              '--purpose',
              'Invalid',
              '--json',
            ]);
        expect(invalid.exitCode, 2);
        expect(invalid.render(), isNot(contains('SYNTHETIC-NO-ECHO')));
        expect(service.owner.requests, hasLength(2));
      },
    );

    test(
      'credential search excludes undiscoverable entries, accounts and material',
      () async {
        final c = await service.owner.createStringCredential(
          name: '飞牛 NAS',
          publicPurpose: '管理入口',
          secret: 'SYNTHETIC-PRIVATE-PASSWORD',
        );
        await service.owner.updateCredentialMetadata(
          c.id,
          c.revision,
          name: c.name,
          publicPurpose: c.publicPurpose,
          privateNote: 'PRIVATE-NOTE',
          suggestedBinding: c.suggestedBinding,
          discoverable: true,
        );
        await repository.commitCredentials([
          for (final item in repository.managedCredentials)
            item.id == c.id
                ? item.copy(
                    account: 'PRIVATE-ACCOUNT',
                    modifiedAt: item.modifiedAt,
                  )
                : item,
        ], repository.credentialMaterials);
        await service.owner.createStringCredential(
          name: '飞牛 hidden',
          publicPurpose: 'hidden',
          secret: 'HIDDEN-MATERIAL',
        );
        final result = await call(['credentials', 'list', '--query', '飞牛']);
        expect(result.exitCode, 0);
        final rows = (result.output['data'] as Map)['credentials'] as List;
        expect(rows.single['credentialId'], c.id);
        for (final value in [
          'SYNTHETIC-PRIVATE-PASSWORD',
          'PRIVATE-ACCOUNT',
          'PRIVATE-NOTE',
          'HIDDEN-MATERIAL',
        ]) {
          expect(result.render(), isNot(contains(value)));
        }
        expect(
          (await call(['credentials', 'list', '--limit', '0'])).exitCode,
          2,
        );
      },
    );

    test(
      'starting a second chat issues a distinct sessionToken without overwriting state',
      () async {
        final second = await ChiyoCli(environment: baseEnv).run([
          'chat',
          'start',
          '--agent',
          'Other',
          '--id',
          'other-chat',
          '--label',
          'Other',
          '--json',
        ]);
        expect(second.exitCode, 0, reason: second.render());
        final secondToken =
            (second.output['data'] as Map)['sessionToken'] as String;
        expect(secondToken, isNot(sessionToken));
        final firstShown = await call(['chat', 'show']);
        expect((firstShown.output['data'] as Map)['chatId'], 'current-chat');
        final secondShown = await ChiyoCli(
          environment: {...baseEnv, 'CHIYO_SESSION_TOKEN': secondToken},
        ).run(['chat', 'show', '--json']);
        expect((secondShown.output['data'] as Map)['chatId'], 'other-chat');
      },
    );

    test(
      'template examples come from the current plugin catalog, including all variants',
      () async {
        var pluginVersion = '1.0.0';
        service.owner.configureInformationTemplates(
          () => InformationTemplateCatalog(
            version: 1,
            plugins: const [],
            templates: [
              InformationTemplateDescription(
                id: 'example/note',
                name: 'Example note',
                version: pluginVersion,
                digest: 'a' * 64,
                enabled: true,
                definition: {
                  'fields': [
                    {'key': 'body', 'label': 'Body', 'type': 'text'},
                  ],
                  'instructions': 'Fill the current plugin fields.',
                  'example': {
                    'name': 'Synthetic example',
                    'values': {'body': pluginVersion},
                  },
                },
              ),
            ],
          ),
        );
        final list = await call(['templates', 'list']);
        expect(list.exitCode, 0);
        expect(
          ((list.output['data'] as Map)['templates'] as List).single['id'],
          'example/note',
        );
        final first = await call(['templates', 'examples', 'example/note']);
        expect(first.exitCode, 0);
        expect(((first.output['data'] as Map)['example'] as Map)['values'], {
          'body': '1.0.0',
        });
        pluginVersion = '2.0.0';
        final changed = await call(['templates', 'show', 'example/note']);
        expect(
          ((changed.output['data'] as Map)['template'] as Map)['version'],
          '2.0.0',
        );
      },
    );
  });

  test(
    'real executable emits one JSON result and a meaningful nonzero exit',
    () async {
      final result = await Process.run(
        Platform.resolvedExecutable,
        ['run', 'bin/chiyo.dart', '--json', 'requests', 'list'],
        environment: {
          'CHIYO_SESSION_TOKEN': '',
          'CHIYO_CONNECTION_DIRECTORY': '',
        },
        stdoutEncoding: utf8,
        stderrEncoding: utf8,
      );
      expect(result.exitCode, 3);
      expect(result.stderr, isEmpty);
      final output = jsonDecode(result.stdout as String) as Map;
      expect(output['schemaVersion'], 1);
      expect(output['ok'], false);
      expect((output['error'] as Map)['code'], 'session_required');
    },
  );
}
