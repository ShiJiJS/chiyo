@TestOn('windows')
library;

import 'dart:convert';
import 'dart:io';
import 'package:info_core/agent_server.dart';
import 'package:info_core/info_core.dart';
import 'package:info_remote/app_endpoint.dart';
import 'package:test/test.dart';

void main() {
  final delivery = Platform.environment['INFO_TEST_DELIVERY'];
  final executable = delivery == null
      ? Platform.environment['CHIYO_TEST_EXECUTABLE']
      : '$delivery/cli/chiyo.exe';

  group(
    'compiled chiyo on Windows',
    () {
      late Directory root;
      late String binary;
      late InformationService service;
      late AgentServer server;
      late String appToken;
      late String endpointDir;
      late String stateDir;
      final inherited = Map<String, String>.from(Platform.environment)
        ..removeWhere(
          (key, _) => key.startsWith('CHIYO_') || key.startsWith('CODEX_'),
        );

      Future<ProcessResult> run(
        List<String> args, {
        String? sessionToken,
        Map<String, String> environment = const {},
        String? input,
      }) async {
        final process = await Process.start(
          binary,
          args,
          workingDirectory: root.path,
          environment: {
            ...inherited,
            'CHIYO_CONNECTION_DIRECTORY': endpointDir,
            'CHIYO_STATE_DIR': stateDir,
            'CHIYO_SESSION_TOKEN': ?sessionToken,
            ...environment,
          },
          includeParentEnvironment: false,
        );
        final output = process.stdout.transform(utf8.decoder).join();
        final errors = process.stderr.transform(utf8.decoder).join();
        if (input != null) process.stdin.write(input);
        await process.stdin.close();
        final code = await process.exitCode.timeout(
          const Duration(seconds: 15),
        );
        return ProcessResult(process.pid, code, await output, await errors);
      }

      Map<String, dynamic> json(ProcessResult result) {
        expect(result.stderr, isEmpty);
        return jsonDecode(result.stdout as String) as Map<String, dynamic>;
      }

      setUp(() async {
        final base = Directory('../../build/wcli').absolute;
        await base.create(recursive: true);
        root = await Directory(
          await base.resolveSymbolicLinks(),
        ).createTemp('终端 ctx ');
        final cli = await Directory(
          '${root.path}/安装 包/cli',
        ).create(recursive: true);
        binary = (await File(executable!).copy('${cli.path}/chiyo.exe')).path;
        service = InformationService(
          repository: MemoryInformationRepository([
            InformationItem('fixture', 'Synthetic Windows fixture', '', 1, [
              const InformationField(
                'host',
                'Host',
                '',
                'synthetic.invalid',
                1,
              ),
            ]),
          ]),
        );
        appToken = '${'A' * 22}.${'B' * 43}';
        server = await AgentServer.start(
          service.agent,
          port: 0,
          connectionToken: appToken,
          libraryId: 'windows-chiyo-library',
        );
        endpointDir = '${root.path}/endpoint';
        stateDir = '${root.path}/state';
        await AppEndpointStore(endpointDir).publish(
          AppEndpoint(
            port: server.port,
            pid: pid,
            token: appToken,
            libraryId: 'windows-chiyo-library',
          ),
        );
      });
      tearDown(() async {
        await server.close();
        await service.close();
        final base = Directory('../../build/wcli').absolute;
        final resolved = await root.resolveSymbolicLinks();
        if (!resolved.startsWith('${await base.resolveSymbolicLinks()}\\')) {
          throw StateError('CLI fixture escaped its build directory');
        }
        await root.delete(recursive: true);
      });

      Future<String> start(String chatId) async {
        final result = await run([
          'chat',
          'start',
          '--agent',
          'Windows QA',
          '--id',
          chatId,
          '--label',
          'Windows 合成终端',
          '--json',
        ]);
        expect(result.exitCode, 0, reason: result.stdout as String);
        final parsed = json(result);
        expect(parsed['ok'], true);
        final data = parsed['data'] as Map<String, dynamic>;
        final sessionToken = data['sessionToken'] as String;
        expect(sessionToken, isNotEmpty);
        expect(result.stdout, isNot(contains(appToken)));
        return sessionToken;
      }

      test(
        'Unicode/space executable emits UTF-8 help and session errors',
        () async {
          for (final args in [
            ['--help'],
            ['fill', '--help'],
            ['fill', 'request', '--help'],
            ['chat', 'start', '--help'],
            ['doctor', '--help'],
          ]) {
            final result = await run([...args, '--json']);
            expect(result.exitCode, 0);
            final value = json(result);
            expect(value['schemaVersion'], 1);
            expect(value['ok'], true);
            expect((value['data'] as Map)['help'], contains('用法：chiyo'));
          }
          final noSession = await run(['requests', 'list', '--json']);
          expect(noSession.exitCode, 3);
          expect(
            (json(noSession)['error'] as Map)['code'],
            'session_required',
          );
        },
      );

      test(
        'a fresh SDK-free PowerShell discovers chiyo through only its PATH',
        () async {
          final windows = Platform.environment['SystemRoot']!;
          final result = await Process.run(
            '$windows/System32/WindowsPowerShell/v1.0/powershell.exe',
            [
              '-NoProfile',
              '-NonInteractive',
              '-Command',
              r'''
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false)
$command = Get-Command chiyo.exe -CommandType Application -ErrorAction Stop
$helpText = & chiyo.exe fill request --help --json
if ($LASTEXITCODE -ne 0) { throw 'Compiled help command failed.' }
@{ resolved=$command.Source; help=($helpText | ConvertFrom-Json) } | ConvertTo-Json -Depth 6 -Compress
''',
            ],
            workingDirectory: root.path,
            environment: {
              ...inherited,
              'PATH':
                  '${File(binary).parent.path};$windows/System32;$windows;$windows/System32/WindowsPowerShell/v1.0',
            },
            includeParentEnvironment: false,
            stdoutEncoding: utf8,
            stderrEncoding: utf8,
          );
          expect(result.exitCode, 0, reason: result.stderr as String);
          final observed = json(result);
          expect(
            (observed['resolved'] as String)
                .replaceAll('\\', '/')
                .toLowerCase(),
            binary.replaceAll('\\', '/').toLowerCase(),
          );
          expect((observed['help'] as Map)['ok'], true);
          expect(
            ((observed['help'] as Map)['data'] as Map)['help'],
            contains('--selector'),
          );
        },
      );

      test(
        'separate terminals keep private chats apart after reopening and ending one',
        () async {
          final a = await start('same-public-chat-id');
          final b = await start('same-public-chat-id');
          expect(a, isNot(b));
          final raResult = await run([
            'access',
            'request',
            '--item',
            'fixture',
            '--field',
            'host',
            '--purpose',
            'Windows A only',
            '--operation',
            'terminal-a-request',
            '--json',
          ], sessionToken: a);
          final rbResult = await run([
            'access',
            'request',
            '--item',
            'fixture',
            '--field',
            'host',
            '--purpose',
            'Windows B only',
            '--operation',
            'terminal-b-request',
            '--json',
          ], sessionToken: b);
          expect(raResult.exitCode, 0, reason: raResult.stdout as String);
          expect(rbResult.exitCode, 0, reason: rbResult.stdout as String);
          final raId = (json(raResult)['data'] as Map)['requestId'] as String;
          final rbId = (json(rbResult)['data'] as Map)['requestId'] as String;
          final lists = await Future.wait([
            run(['requests', 'list', '--json'], sessionToken: a),
            run(['requests', 'list', '--json'], sessionToken: b),
          ]);
          for (var index = 0; index < lists.length; index++) {
            expect(lists[index].exitCode, 0);
            final records =
                (json(lists[index])['data'] as Map)['records'] as List;
            expect(records.map((row) => (row as Map)['id']).toList(), [
              index == 0 ? raId : rbId,
            ]);
            expect(
              lists[index].stdout,
              isNot(contains(index == 0 ? rbId : raId)),
            );
          }
          final reopened = await run(['chat', 'show', '--json'], sessionToken: a);
          expect(reopened.exitCode, 0);
          expect(
            (json(reopened)['data'] as Map)['libraryId'],
            'windows-chiyo-library',
          );
          final ended = await run(['chat', 'end', '--json'], sessionToken: a);
          expect(ended.exitCode, 0);
          expect(json(ended)['ok'], true);
          expect(
            (await run(['chat', 'show', '--json'], sessionToken: a)).exitCode,
            3,
          );
          expect(
            (await run(['chat', 'show', '--json'], sessionToken: b)).exitCode,
            0,
          );
        },
      );

      test(
        '--session flag selects only the supplied sessionToken and writes no context files',
        () async {
          final sessionToken = await start('flag-terminal');
          final result = await run([
            '--session',
            sessionToken,
            'chat',
            'show',
            '--json',
          ]);
          expect(result.exitCode, 0, reason: result.stdout as String);
          expect(json(result)['ok'], true);
          expect(
            (json(result)['data'] as Map)['libraryId'],
            'windows-chiyo-library',
          );
          expect(result.stdout, isNot(contains(appToken)));
          final contextFiles = await root
              .list(recursive: true)
              .where((entity) => entity.path.endsWith('context.json'))
              .toList();
          expect(contextFiles, isEmpty);
        },
      );
    },
    skip: executable == null
        ? 'Set CHIYO_TEST_EXECUTABLE or INFO_TEST_DELIVERY for the compiled entry.'
        : false,
  );
}
