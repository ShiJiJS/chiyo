import 'dart:convert';
import 'dart:io';
import 'package:info_cli/chiyo_cli.dart';
import 'package:info_cli/chiyo_intents.dart';
import 'package:info_core/agent_server.dart';
import 'package:info_core/info_core.dart';
import 'package:info_remote/app_endpoint.dart';
import 'package:info_remote/private_connection_files.dart';
import 'package:test/test.dart';

void main() {
  late Directory root;
  late MemoryInformationRepository repo;
  late InformationService service;
  late AgentServer server;
  late Map<String, String> baseEnv;
  late String sessionToken;
  late File business;
  var generation = 1;
  InformationTemplateDescription template(String id) =>
      InformationTemplateDescription(
        id: id,
        name: 'Synthetic $id',
        version: '$generation',
        digest: '$generation' * 64,
        enabled: true,
        definition: {
          'recordKind': id == 'credential' ? 'credential' : 'information',
          if (id == 'credential')
            'credential': {
              'form': 'string',
              'secretKind': 'token',
              'suggestedBinding': 'TEST',
            },
          'fields': [
            if (id == 'note')
              {
                'key': 'body',
                'label': 'Body',
                'type': 'text',
                'required': true,
              },
            if (id == 'file')
              {
                'key': 'source',
                'label': 'Source',
                'type': 'file',
                'required': true,
              },
          ],
          'sections': [],
          'relations': [],
          'instructions': 'Use only synthetic test inputs.',
          'example': {'name': 'Synthetic example', 'values': {}},
        },
      );
  Future<ChiyoRunResult> call(
    List<String> args, {
    Map<String, dynamic>? stdin,
  }) => ChiyoCli(
    environment: {...baseEnv, 'CHIYO_SESSION_TOKEN': sessionToken},
    input: stdin == null
        ? const Stream.empty()
        : Stream.value(utf8.encode(jsonEncode(stdin))),
  ).run([...args, '--json']);
  Map<String, dynamic> note([String value = 'PRIVATE-SYNTHETIC-NOTE']) => {
    'title': 'Synthetic intake',
    'purpose': 'Store a test note',
    'items': [
      {
        'key': 'note',
        'name': 'Synthetic note',
        'templateId': 'note',
        'values': {'body': value},
      },
    ],
  };
  Future<String> check({Map<String, dynamic>? body}) async {
    if (body != null) await business.writeAsString(jsonEncode(body));
    final checked = await call([
      'proposals',
      'check',
      '--input',
      business.path,
    ]);
    expect(checked.exitCode, 0, reason: checked.render());
    return (checked.output['data'] as Map)['checkId'] as String;
  }

  setUp(() async {
    generation = 1;
    root = await Directory.systemTemp.createTemp('chiyo-proposals-');
    repo = MemoryInformationRepository();
    service = InformationService(repository: repo);
    service.owner.configureInformationTemplates(
      () => InformationTemplateCatalog(
        version: generation,
        plugins: [],
        templates: [
          for (final id in ['note', 'file', 'credential']) template(id),
        ],
      ),
    );
    const token =
        'AAAAAAAAAAAAAAAAAAAAAA.BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB';
    server = await AgentServer.start(
      service.agent,
      port: 0,
      connectionToken: token,
      libraryId: 'synthetic-library-1234',
    );
    await AppEndpointStore('${root.path}/endpoint').publish(
      AppEndpoint(
        port: server.port,
        pid: pid,
        token: token,
        libraryId: 'synthetic-library-1234',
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
      'Fresh Agent',
      '--id',
      'proposal-chat',
      '--label',
      'Synthetic proposal CLI',
      '--json',
    ]);
    expect(opened.exitCode, 0, reason: opened.render());
    sessionToken = (opened.output['data'] as Map)['sessionToken'] as String;
    business = File('${root.path}/input.json');
  });
  tearDown(() async {
    await server.close();
    await service.close();
    await root.delete(recursive: true);
  });
  test(
    'checked updates remain proposals until approval and do not repeat on submission retry',
    () async {
      final item = await service.owner.createInformation(
        'Synthetic old title',
        '',
        [const FieldInput('Body', '', 'PRIVATE-SYNTHETIC-EXISTING')],
      );
      await business.writeAsString(
        jsonEncode({
          'title': 'Rename synthetic note',
          'purpose': 'Update the test title',
          'update': {
            'itemId': item.id,
            'baseVersion': item.version,
            'name': 'Synthetic new title',
          },
        }),
      );
      final checked = await call([
        'proposals',
        'check',
        '--kind',
        'update',
        '--input',
        business.path,
      ]);
      expect(checked.exitCode, 0, reason: checked.render());
      expect(repo.updateProposals, isEmpty);
      final id = (checked.output['data'] as Map)['checkId'] as String;
      final args = [
        'proposals',
        'submit',
        '--kind',
        'update',
        '--check',
        id,
        '--input',
        business.path,
        '--operation',
        'rename-once',
      ];
      final submitted = await call(args);
      expect(submitted.exitCode, 0, reason: submitted.render());
      expect((await call(args)).exitCode, 0);
      expect(repo.updateProposals, hasLength(1));
      expect(service.owner.information.single.name, 'Synthetic old title');
      final proposal = repo.updateProposals.single;
      await service.owner.confirmUpdate(proposal.id, proposal.version);
      expect(service.owner.information.single.name, 'Synthetic new title');
      expect((await call(['operations', 'retry', 'rename-once'])).exitCode, 0);
      expect(repo.updateProposals, hasLength(1));
      expect(submitted.render(), isNot(contains('PRIVATE-SYNTHETIC-EXISTING')));
    },
  );
  test(
    'checked deletion submits once, remains pending until approval and can be recovered by its original operation',
    () async {
      final item = await service.owner.createInformation(
        'Synthetic retained item',
        '',
        [const FieldInput('Body', '', 'PRIVATE-KEEP-UNTIL-APPROVED')],
      );
      await business.writeAsString(
        jsonEncode({
          'title': 'Remove synthetic item',
          'purpose': 'Clean synthetic test data',
          'itemId': item.id,
          'baseVersion': item.version,
        }),
      );
      final checked = await call([
        'proposals',
        'check',
        '--kind',
        'delete',
        '--input',
        business.path,
      ]);
      expect(checked.exitCode, 0, reason: checked.render());
      expect(repo.deleteProposals, isEmpty);
      final checkId = (checked.output['data'] as Map)['checkId'] as String;
      final args = [
        'proposals',
        'submit',
        '--kind',
        'delete',
        '--check',
        checkId,
        '--input',
        business.path,
        '--operation',
        'delete-once',
      ];
      final submitted = await call(args);
      expect(submitted.exitCode, 0, reason: submitted.render());
      expect((await call(args)).exitCode, 0);
      expect(repo.deleteProposals, hasLength(1));
      expect(service.owner.information.single.id, item.id);
      final proposal = repo.deleteProposals.single;
      await service.owner.confirmDelete(proposal.id, proposal.version);
      expect(service.owner.information, isEmpty);
      final recovered = await call(['operations', 'retry', 'delete-once']);
      expect(recovered.exitCode, 0, reason: recovered.render());
      expect((recovered.output['data'] as Map)['requestId'], proposal.id);
      expect((await call(args)).exitCode, 0);
      expect(repo.deleteProposals, hasLength(1));
      expect(repo.recycleEntries, hasLength(1));
      expect(
        submitted.render(),
        isNot(contains('PRIVATE-KEEP-UNTIL-APPROVED')),
      );
    },
  );
  test(
    'check freezes dynamic definitions, stores no source text, submits once and recovers by operation',
    () async {
      final checked = await check(body: note());
      expect(repo.importProposals, isEmpty);
      final listBefore = await call(['operations', 'list']);
      expect((listBefore.output['data'] as Map)['localIntents'], isEmpty);
      final args = [
        'proposals',
        'submit',
        '--check',
        checked,
        '--input',
        business.path,
        '--operation',
        'submit-note',
      ];
      final submitted = await call(args);
      expect(submitted.exitCode, 0, reason: submitted.render());
      expect(repo.importProposals, hasLength(1));
      expect(repo.importProposals.single.agentName, 'Fresh Agent');
      expect(repo.importProposals.single.title, 'Synthetic intake');
      expect(repo.items, isEmpty);
      expect((await call(args)).exitCode, 0);
      expect((await call(['operations', 'retry', 'submit-note'])).exitCode, 0);
      expect(repo.importProposals, hasLength(1));
      await for (final file in Directory(
        '${root.path}/state',
      ).list(recursive: true)) {
        if (file is File && file.path.endsWith('.json')) {
          expect(
            jsonEncode(
              await PrivateConnectionFiles.read(
                file,
                maxBytes: ChiyoIntentStore.maxCheckBytes,
              ),
            ),
            isNot(contains('PRIVATE-SYNTHETIC-NOTE')),
          );
        }
      }
    },
  );
  test(
    'modified source or template is rejected before upload or proposal mutation',
    () async {
      final checked = await check(body: note());
      await business.writeAsString(jsonEncode(note('CHANGED-SYNTHETIC')));
      expect(
        (await call([
          'proposals',
          'submit',
          '--check',
          checked,
          '--input',
          business.path,
        ])).exitCode,
        8,
      );
      await business.writeAsString(jsonEncode(note()));
      generation = 2;
      final changed = await call([
        'proposals',
        'submit',
        '--check',
        checked,
        '--input',
        business.path,
      ]);
      expect(changed.exitCode, 8, reason: changed.render());
      expect(repo.importProposals, isEmpty);
      expect((await repo.informationFileStagingUsage()).files, 0);
    },
  );
  test(
    'relative attachment files are checked without upload, changed bytes cannot submit',
    () async {
      final file = File('${root.path}/source.md');
      await file.writeAsString('PRIVATE-SYNTHETIC-ATTACHMENT');
      final checked = await check(
        body: {
          'title': 'Synthetic file',
          'purpose': 'Store test file',
          'items': [
            {
              'key': 'file',
              'name': 'Synthetic source',
              'templateId': 'file',
              'values': {'source': 'primary'},
              'attachments': [
                {
                  'key': 'primary',
                  'name': 'Source',
                  'templateField': 'source',
                  'currentVersion': 1,
                  'versions': [
                    {'filePath': 'source.md'},
                  ],
                },
              ],
            },
          ],
        },
      );
      expect((await repo.informationFileStagingUsage()).files, 0);
      await file.writeAsString('CHANGED-SYNTHETIC-ATTACHMENT');
      final bad = await call([
        'proposals',
        'submit',
        '--check',
        checked,
        '--input',
        business.path,
      ]);
      expect(bad.exitCode, 8, reason: bad.render());
      expect((await repo.informationFileStagingUsage()).files, 0);
      expect(repo.importProposals, isEmpty);
      final again = await check();
      final submitted = await call([
        'proposals',
        'submit',
        '--check',
        again,
        '--input',
        business.path,
        '--operation',
        'submit-file',
      ]);
      expect(submitted.exitCode, 0, reason: submitted.render());
      expect(repo.importProposals, hasLength(1));
      expect((await repo.informationFileStagingUsage()).files, 1);
      expect(
        (await call([
          'proposals',
          'submit',
          '--check',
          again,
          '--input',
          business.path,
          '--operation',
          'submit-file',
        ])).exitCode,
        0,
      );
      expect((await repo.informationFileStagingUsage()).files, 1);
    },
  );
  test(
    'stdin token stays out of local journals and every check remains chat scoped',
    () async {
      final input = {
        'title': 'Synthetic token',
        'purpose': 'Store synthetic token',
        'items': [
          {
            'key': 'token',
            'name': 'Synthetic token',
            'templateId': 'credential',
            'credential': {
              'source': 'agentString',
              'contextExposed': true,
              'secret': 'PRIVATE-SYNTHETIC-TOKEN',
            },
          },
        ],
      };
      final checked = await call([
        'proposals',
        'check',
        '--input',
        '-',
      ], stdin: input);
      expect(checked.exitCode, 0, reason: checked.render());
      final id = (checked.output['data'] as Map)['checkId'] as String;
      final submitted = await call([
        'proposals',
        'submit',
        '--check',
        id,
        '--input',
        '-',
        '--operation',
        'stdin-token',
      ], stdin: input);
      expect(submitted.exitCode, 0, reason: submitted.render());
      expect(repo.importProposals, hasLength(1));
      await for (final file in Directory('${root.path}/state').list(recursive: true)) {
        if (file is File && file.path.endsWith('.json')) {
          expect(
            jsonEncode(
              await PrivateConnectionFiles.read(
                file,
                maxBytes: ChiyoIntentStore.maxCheckBytes,
              ),
            ),
            isNot(contains('PRIVATE-SYNTHETIC-TOKEN')),
          );
        }
      }
      final other = await ChiyoCli(environment: baseEnv).run([
        'chat',
        'start',
        '--agent',
        'Fresh Agent',
        '--id',
        'other-chat',
        '--label',
        'Other chat',
        '--json',
      ]);
      expect(other.exitCode, 0, reason: other.render());
      final otherToken = (other.output['data'] as Map)['sessionToken'] as String;
      final denied = await ChiyoCli(
        environment: {...baseEnv, 'CHIYO_SESSION_TOKEN': otherToken},
        input: Stream.value(utf8.encode(jsonEncode(input))),
      ).run(['proposals', 'submit', '--check', id, '--input', '-', '--json']);
      expect(denied.exitCode, 8);
      expect(repo.importProposals, hasLength(1));
    },
  );
}
