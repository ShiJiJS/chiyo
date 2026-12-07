import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:info_core/info_core.dart' as core;
import 'package:info_storage/info_storage.dart';
import 'package:info_desktop/information_files.dart';
import 'package:info_desktop/workspace/host_file_selection.dart';
import 'package:info_desktop/workspace/host_import_dialog.dart';
import 'package:info_desktop/workspace/host_settings.dart';
import 'package:info_desktop/workspace/library_controller.dart';
import 'package:info_desktop/workspace/library_edit_dialog.dart';
import 'package:info_desktop/workspace/owner_workspace_hosts.dart';
import 'package:info_desktop/workspace/owner_workspace_source.dart';
import 'package:info_desktop/workspace/workspace_source.dart';
import 'package:info_desktop/workspace/zhiyu_theme.dart';

class _Keys implements DatabaseKeyStore {
  List<int>? value;
  @override
  Future<List<int>?> read() async => value;
  @override
  Future<void> create(List<int> bytes) async {
    value = List.of(bytes);
  }
}

class _NoopPicker implements InformationFilePicker {
  @override
  Future<String?> choose() async => null;
  @override
  Future<String?> saveAs(String name) async => null;
}

String _syntheticKey(int seed) {
  final algorithm = utf8.encode('ssh-ed25519');
  return base64Encode([
    0,
    0,
    0,
    algorithm.length,
    ...algorithm,
    0,
    0,
    0,
    32,
    ...List.filled(32, seed),
  ]);
}

Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 15; i++) {
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pump(const Duration(milliseconds: 20));
  }
  await tester.pumpAndSettle();
}

Future<T> _drive<T>(WidgetTester t, Future<T> Function() action) async {
  var done = false;
  T? result;
  Object? error;
  StackTrace? trace;
  action().then(
    (v) {
      result = v;
      done = true;
    },
    onError: (Object e, StackTrace st) {
      error = e;
      trace = st;
      done = true;
    },
  );
  for (var i = 0; i < 100 && !done; i++) {
    await t.runAsync(() => Future<void>.delayed(Duration.zero));
    await t.pump(const Duration(milliseconds: 20));
  }
  expect(done, isTrue, reason: 'Async operation did not settle');
  if (error != null) Error.throwWithStackTrace(error!, trace!);
  return result as T;
}

void main() {
  test(
    'OwnerWorkspaceHosts stageMerge appends new host keys without losing existing hosts and toggles local known_hosts option',
    () async {
      final root = await Directory.systemTemp.createTemp('t7-owner-hosts-');
      final repo = await EncryptedInformationRepository.open(
        root.path,
        _Keys(),
      );
      final service = core.InformationService(repository: repo);
      final hosts = OwnerWorkspaceHosts(
        owner: service.owner,
        changed: () {},
        picker: _NoopPicker(),
      );
      addTearDown(() async {
        hosts.dispose();
        await service.close();
        await repo.close();
        await root.delete(recursive: true);
      });

      expect(await hosts.readAllowLocalKnownHosts(), isFalse);
      await hosts.setAllowLocalKnownHosts(true);
      expect(await hosts.readAllowLocalKnownHosts(), isTrue);
      expect(service.owner.sshAllowLocalKnownHosts, isTrue);

      final firstLine = '[first.example]:2222 ssh-ed25519 ${_syntheticKey(1)}\n';
      final firstSel = await hosts.stageMerge('known_hosts', utf8.encode(firstLine));
      final firstPreview = await hosts.previewImport(firstSel.selectionId);
      await hosts.importFile(
        WorkspaceHostImportChange(workspaceOperationId(), firstPreview),
      );

      final secondLine = 'second.example ssh-ed25519 ${_syntheticKey(2)}\n';
      final secondSel = await hosts.stageMerge(
        'known_hosts',
        utf8.encode(secondLine),
      );
      final secondPreview = await hosts.previewImport(secondSel.selectionId);
      expect(secondPreview.entries.length, 2);
      await hosts.importFile(
        WorkspaceHostImportChange(workspaceOperationId(), secondPreview),
      );

      final stored = utf8.decode(service.owner.sshKnownHosts!.bytes);
      expect(stored, contains('[first.example]:2222'));
      expect(stored, contains('second.example'));
    },
  );

  test(
    'readLocalKnownHostsFile validates local file and reports clear error when absent',
    () async {
      final root = await Directory.systemTemp.createTemp('desktop-local-kh-');
      addTearDown(() => root.delete(recursive: true));
      await expectLater(
        readLocalKnownHostsFile(path: '${root.path}/missing'),
        throwsA(
          isA<WorkspaceFailure>().having((e) => e.code, 'code', 'not_found'),
        ),
      );
      final file = File('${root.path}/known_hosts');
      await file.writeAsString(
        '203.0.113.10 ssh-ed25519 ${_syntheticKey(9)}\n',
      );
      final selected = await readLocalKnownHostsFile(path: file.path);
      expect(selected.name, '~/.ssh/known_hosts');
      expect(utf8.decode(selected.bytes), contains('203.0.113.10'));
    },
  );

  testWidgets(
    'HostSettingsPanel shows clear local known_hosts explanation switch and paste dialog merges entries',
    (tester) async {
      tester.view.physicalSize = const Size(1440, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final root = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('t7-hosts-panel-'),
      ))!;
      final repo = (await tester.runAsync(
        () => EncryptedInformationRepository.open(root.path, _Keys()),
      ))!;
      final service = core.InformationService(repository: repo);
      final hosts = OwnerWorkspaceHosts(
        owner: service.owner,
        changed: () {},
        picker: _NoopPicker(),
      );
      final source = OwnerWorkspaceSource(
        owner: service.owner,
        hosts: hosts,
        refreshInterval: Duration.zero,
      );
      try {
        await tester.pumpWidget(
          MaterialApp(
            theme: zhiyuTheme(Brightness.light),
            home: Scaffold(
              body: SingleChildScrollView(
                child: Builder(
                  builder: (context) => HostSettingsPanel(
                    source: hosts,
                    changes: source.changes,
                    onOpen: (_) {},
                    onImport: () {},
                    onPaste: () => showHostPasteImport(context, hosts),
                    onSyncLocal: () {},
                  ),
                ),
              ),
            ),
          ),
        );
        await _settle(tester);

        expect(
          find.text('同时信任本机连过的 SSH 服务器（参考 ~/.ssh/known_hosts）'),
          findsOneWidget,
        );
        expect(find.textContaining('平时在这台电脑终端连过'), findsOneWidget);
        expect(find.byKey(const ValueKey('host-paste')), findsOneWidget);
        expect(find.byKey(const ValueKey('host-sync-local')), findsOneWidget);

        await tester.tap(
          find.byKey(const ValueKey('host-allow-local-known-hosts')),
        );
        await _settle(tester);
        expect(service.owner.sshAllowLocalKnownHosts, isTrue);

        await tester.tap(find.byKey(const ValueKey('host-paste')));
        await _settle(tester);
        await tester.enterText(
          find.byKey(const ValueKey('host-paste-input')),
          '203.0.113.10 ssh-ed25519 ${_syntheticKey(3)}',
        );
        await tester.tap(find.byKey(const ValueKey('host-paste-preview')));
        await _settle(tester);
        expect(find.text('合并后共 1 条主机记录'), findsOneWidget);

        await tester.tap(find.byKey(const ValueKey('host-paste-submit')));
        await _settle(tester);
        expect(service.owner.sshKnownHosts, isNotNull);
        expect(
          utf8.decode(service.owner.sshKnownHosts!.bytes),
          contains('203.0.113.10'),
        );
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        hosts.dispose();
        await _drive(tester, source.dispose);
        await _drive(tester, service.close);
        await _drive(tester, repo.close);
        await _drive(tester, () => root.delete(recursive: true));
      }
    },
  );

  testWidgets(
    'LibraryEditDialog displays SSH known_hosts hint when creating a server record',
    (tester) async {
      tester.view.physicalSize = const Size(1440, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final service = core.InformationService(
        repository: core.MemoryInformationRepository(),
      );
      final hosts = OwnerWorkspaceHosts(
        owner: service.owner,
        changed: () {},
        picker: _NoopPicker(),
      );
      final source = OwnerWorkspaceSource(
        owner: service.owner,
        hosts: hosts,
        refreshInterval: Duration.zero,
      );
      final controller = LibraryController(source);
      try {
        await _drive(tester, () => controller.load(const WorkspaceQuery()));

        await tester.pumpWidget(
          MaterialApp(
            theme: zhiyuTheme(Brightness.light),
            home: Scaffold(
              body: Builder(
                builder: (context) => ElevatedButton(
                  onPressed: () {
                    showLibraryEditor(
                      context,
                      controller,
                      selectedType: const WorkspaceType(
                        'server',
                        '服务器',
                        'server',
                      ),
                    );
                  },
                  child: const Text('open'),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text('open'));
        await _settle(tester);

        expect(
          find.byKey(const ValueKey('server-known-hosts-hint')),
          findsOneWidget,
        );
        expect(find.textContaining('同时信任本机连过的 SSH 服务器'), findsOneWidget);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        controller.dispose();
        hosts.dispose();
        await _drive(tester, source.dispose);
        await _drive(tester, service.close);
      }
    },
  );
}
