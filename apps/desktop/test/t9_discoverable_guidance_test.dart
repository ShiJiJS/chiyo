import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:info_core/info_core.dart' as core;
import 'package:info_desktop/credential_dialogs.dart';
import 'package:info_desktop/credential_management.dart';
import 'package:info_desktop/ui.dart';
import 'package:info_desktop/workspace/library_credential_editor.dart';
import 'package:info_desktop/workspace/owner_workspace_source.dart';
import 'package:info_desktop/workspace/sample_workspace_source.dart';
import 'package:info_desktop/workspace/workspace_source.dart';
import 'package:info_desktop/workspace/zhiyu_theme.dart';
import 'package:info_storage/info_storage.dart';
import 'package:info_workspace/owner_workspace_credentials.dart';

class _TestKeys implements DatabaseKeyStore {
  List<int>? value;
  @override
  Future<List<int>?> read() async => value;
  @override
  Future<void> create(List<int> bytes) async => value = List.of(bytes);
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
  testWidgets(
    'LibraryCredentialEditor defaults discoverable to false with prominent guidance and hides off-hint once checked',
    (tester) async {
      tester.view.physicalSize = const Size(1440, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final source = SampleWorkspaceSource();
      addTearDown(source.dispose);
      final catalog = await source.loadCatalog();

      await tester.pumpWidget(
        MaterialApp(
          theme: zhiyuTheme(Brightness.light),
          home: Scaffold(
            body: Builder(
              builder: (context) => ElevatedButton(
                onPressed: () {
                  showLibraryCredentialEditor(context, source, catalog);
                },
                child: const Text('open'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();

      final checkboxFinder = find.byKey(
        const ValueKey('credential-edit-discoverable'),
      );
      expect(checkboxFinder, findsOneWidget);
      expect(tester.widget<Checkbox>(checkboxFinder).value, isFalse);
      expect(find.text('允许 AI 发现并申请使用（每次使用仍需审批）'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('credential-discoverable-off-hint')),
        findsOneWidget,
      );
      expect(find.textContaining('保存后 AI 无法在凭据目录中看到这条凭据'), findsOneWidget);

      await tester.ensureVisible(checkboxFinder);
      await tester.tap(checkboxFinder);
      await tester.pumpAndSettle();

      expect(tester.widget<Checkbox>(checkboxFinder).value, isTrue);
      expect(
        find.byKey(const ValueKey('credential-discoverable-off-hint')),
        findsNothing,
      );
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'LibraryCredentialEditor persists default-off vs checked-on discoverable state to real repository and Agent catalog',
    (tester) async {
      tester.view.physicalSize = const Size(1440, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final root = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('t9-lib-cred-'),
      ))!;
      final repo = (await tester.runAsync(
        () => EncryptedInformationRepository.open(root.path, _TestKeys()),
      ))!;
      final service = core.InformationService(repository: repo);
      final source = OwnerWorkspaceSource(
        owner: service.owner,
        refreshInterval: Duration.zero,
      );
      try {
        final catalog = await _drive(tester, source.loadCatalog);
        final ownerCreds = source.credentials as OwnerWorkspaceCredentials;
        Future<WorkspaceCredentialCandidate?> fakePicker(
          WorkspaceCredentialForm? _,
        ) async => ownerCreds.staging.string('SYNTHETIC-WORKSPACE-SECRET');

        await tester.pumpWidget(
          MaterialApp(
            theme: zhiyuTheme(Brightness.light),
            home: Scaffold(
              body: Builder(
                builder: (context) => ElevatedButton(
                  onPressed: () {
                    showLibraryCredentialEditor(
                      context,
                      source,
                      catalog,
                      picker: fakePicker,
                    );
                  },
                  child: const Text('new-cred'),
                ),
              ),
            ),
          ),
        );
        await _settle(tester);

        // 1. Save with default unchecked -> hidden from Agent catalog.
        await tester.tap(find.text('new-cred'));
        await _settle(tester);
        await tester.tap(
          find.byKey(const ValueKey('credential-edit-candidate')),
        );
        await _settle(tester);
        await tester.enterText(
          find.byKey(const ValueKey('credential-edit-name')),
          '默认隐藏凭据',
        );
        await tester.ensureVisible(
          find.byKey(const ValueKey('credential-edit-save')),
        );
        await tester.tap(find.byKey(const ValueKey('credential-edit-save')));
        await _settle(tester);
        expect(service.owner.credentials, hasLength(1));
        expect(service.owner.credentials.single.discoverable, isFalse);
        expect(service.agent.credentialCatalog().credentials, isEmpty);

        // 2. Save with discoverable checked -> visible in Agent catalog.
        await tester.tap(find.text('new-cred'));
        await _settle(tester);
        await tester.tap(
          find.byKey(const ValueKey('credential-edit-candidate')),
        );
        await _settle(tester);
        await tester.enterText(
          find.byKey(const ValueKey('credential-edit-name')),
          '显式可发现凭据',
        );
        final check = find.byKey(
          const ValueKey('credential-edit-discoverable'),
        );
        await tester.ensureVisible(check);
        await tester.tap(check);
        await _settle(tester);
        await tester.ensureVisible(
          find.byKey(const ValueKey('credential-edit-save')),
        );
        await tester.tap(find.byKey(const ValueKey('credential-edit-save')));
        await _settle(tester);

        expect(service.owner.credentials, hasLength(2));
        final visible = service.agent.credentialCatalog().credentials;
        expect(visible, hasLength(1));
        expect(visible.single['name'], '显式可发现凭据');
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await _drive(tester, source.dispose);
        await _drive(tester, service.close);
        await _drive(tester, repo.close);
        await _drive(tester, () => root.delete(recursive: true));
      }
    },
  );

  testWidgets(
    'CredentialEditor defaults discoverable to false with clear hint and persists checked-on discoverable state to Agent catalog',
    (tester) async {
      tester.view.physicalSize = const Size(1440, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final service = (await tester.runAsync(
        () async => core.InformationService(
          repository: core.MemoryInformationRepository(),
        ),
      ))!;
      try {
        await tester.pumpWidget(
          MaterialApp(
            theme: informationTheme(),
            home: Scaffold(
              body: Builder(
                builder: (context) => ElevatedButton(
                  onPressed: () {
                    showDialog<core.ManagedCredential>(
                      context: context,
                      builder: (_) => CredentialEditor(owner: service.owner),
                    );
                  },
                  child: const Text('add'),
                ),
              ),
            ),
          ),
        );

        // 1. Default unchecked save stays hidden from Agent catalog.
        await tester.tap(find.text('add'));
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey('credential-create-discoverable-off-hint')),
          findsOneWidget,
        );
        expect(find.textContaining('当前未勾选（默认关闭）'), findsOneWidget);
        await tester.enterText(
          find.byKey(const ValueKey('credential-name')),
          '隐藏 Token',
        );
        await tester.enterText(
          find.byKey(const ValueKey('credential-secret')),
          'SYNTHETIC-HIDDEN',
        );
        await tester.pumpAndSettle();
        await tester.ensureVisible(
          find.byKey(const ValueKey('save-credential')),
        );
        await tester.tap(find.byKey(const ValueKey('save-credential')));
        await _settle(tester);
        expect(service.owner.credentials, hasLength(1));
        expect(service.owner.credentials.single.discoverable, isFalse);
        expect(service.agent.credentialCatalog().credentials, isEmpty);

        // 2. Checking discoverable hides off-hint and exposes credential in Agent catalog.
        await tester.tap(find.text('add'));
        await tester.pumpAndSettle();
        final toggle = find.byKey(
          const ValueKey('credential-create-discoverable'),
        );
        await tester.ensureVisible(toggle);
        await tester.tap(toggle);
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey('credential-create-discoverable-off-hint')),
          findsNothing,
        );
        expect(find.textContaining('已允许发现'), findsOneWidget);
        await tester.enterText(
          find.byKey(const ValueKey('credential-name')),
          '可见 Token',
        );
        await tester.enterText(
          find.byKey(const ValueKey('credential-secret')),
          'SYNTHETIC-VISIBLE',
        );
        await tester.pumpAndSettle();
        await tester.ensureVisible(
          find.byKey(const ValueKey('save-credential')),
        );
        await tester.tap(find.byKey(const ValueKey('save-credential')));
        await _settle(tester);
        expect(service.owner.credentials, hasLength(2));
        final catalog = service.agent.credentialCatalog().credentials;
        expect(catalog, hasLength(1));
        expect(catalog.single['name'], '可见 Token');
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await _drive(tester, service.close);
      }
    },
  );

  testWidgets(
    'CredentialManagement shows clear discoverable guidance for default-off credentials',
    (tester) async {
      tester.view.physicalSize = const Size(1440, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final service = (await tester.runAsync(
        () async => core.InformationService(
          repository: core.MemoryInformationRepository(),
        ),
      ))!;
      try {
        final cred = (await tester.runAsync(
          () => service.owner.createStringCredential(
            name: 'SSH 密码',
            publicPurpose: '测试服务器',
            secret: 'SYNTHETIC-SECRET',
          ),
        ))!;

        await tester.pumpWidget(
          MaterialApp(
            theme: informationTheme(),
            home: Scaffold(
              body: CredentialManagement(
                owner: service.owner,
                credential: cred,
                action: 'metadata',
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('允许 Agent 发现并申请使用（每次使用仍需审批）'), findsOneWidget);
        expect(find.textContaining('默认关闭（当前未勾选）'), findsOneWidget);
        await tester.tap(find.byKey(const ValueKey('credential-discoverable')));
        await tester.pumpAndSettle();
        expect(find.textContaining('已允许发现'), findsOneWidget);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await _drive(tester, service.close);
      }
    },
  );
}
