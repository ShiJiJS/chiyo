import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:info_core/info_core.dart';
import 'package:info_desktop/main.dart';
import 'credential_use_widget_test.dart' show fixture;

void main() {
  testWidgets(
    'v2 history entries preserve independent credential and field grants and link back to credential',
    (tester) async {
      tester.view.physicalSize = const Size(1440, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.runAsync(() async {
        final (service, session, request) = await fixture();
        try {
          await service.owner.decideCredentialUse(
            request.id,
            approveCredential: true,
            fields: request.fields,
          );
          final fieldGrant = service.agent.claim(session, request.id);
          await service.agent.read(fieldGrant.token, request.fields.single);
          await tester.pumpWidget(InformationApp(service: service, port: 0));
          await tester.pumpAndSettle();
          await tester.tap(find.byKey(const ValueKey('nav-3')));
          await tester.pumpAndSettle();
          expect(
            find.byKey(ValueKey('history-entry-${request.id}')),
            findsOneWidget,
          );
          await tester.tap(find.byKey(ValueKey('history-entry-${request.id}')));
          await tester.pumpAndSettle();
          expect(find.text('2 条记录'), findsOneWidget);
          expect(find.text('文档站发布 Token'), findsOneWidget);
          expect(find.text('凭据值 · 环境变量'), findsOneWidget);
          expect(find.textContaining('synthetic-token'), findsNothing);
          await tester.tap(find.text('撤销使用授权'));
          await tester.pumpAndSettle();
          await tester.tap(find.text('确认撤销'));
          await tester.pumpAndSettle();
          expect(
            service.owner.credentialGrantState(
              service.owner.credentialUseRequests.single,
            ),
            'revoked',
          );
          expect(
            await service.agent.read(fieldGrant.token, request.fields.single),
            'test.example.invalid',
          );
          await tester.ensureVisible(find.text('查看凭据 →'));
          await tester.tap(find.text('查看凭据 →'));
          await tester.pumpAndSettle();
          expect(find.text('文档站发布 Token'), findsWidgets);
          await tester.ensureVisible(find.text('查看使用记录 →'));
          await tester.tap(find.text('查看使用记录 →'));
          await tester.pumpAndSettle();
          expect(
            find.byKey(ValueKey('history-document-${request.id}')),
            findsOneWidget,
          );
          expect(tester.takeException(), isNull);
        } finally {
          await tester.pumpWidget(const SizedBox());
          await service.close();
        }
      });
    },
  );

  testWidgets(
    'archived v1 gh_token history entry still renders read-only historical facts',
    (tester) async {
      tester.view.physicalSize = const Size(1440, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.runAsync(() async {
        final now = DateTime.utc(2026, 10, 18, 12, 0);
        final repo = MemoryInformationRepository();
        final service = InformationService(
          repository: repo,
          clock: () => now,
        );
        try {
          final item = await service.owner.createInformation('测试服务器', '', [
            const FieldInput('服务器地址', '', 'test.example.invalid'),
          ]);
          final c = await service.owner.createStringCredential(
            name: '文档站发布 Token',
            publicPurpose: '发布北辰文档站',
            secret: 'synthetic-token',
          );
          final ref = FieldRef(item.id, item.fields.single.id);
          final archived = CredentialUseRequest.fromJson({
            'protocolVersion': 1,
            'id': 'archived-gh-req-1',
            'chatLabel': '部署北辰文档站',
            'purpose': '发布更新后的北辰文档站，需要使用 GitHub Token 完成本次发布。',
            'alias': 'deploy_token',
            'credentialId': c.id,
            'version': 1,
            'useGeneration': 1,
            'plan': {
              'receiver': 'gh_token',
              'executable': Platform.resolvedExecutable,
              'argv': ['repo', 'view', 'northstar/docs'],
              'cwd': Directory.current.path,
              'env': {
                'GH_TOKEN': {'secret': 'deploy_token'},
              },
              'executableIdentity': {
                'path': Platform.resolvedExecutable,
                'byteLength': 1,
                'modifiedMicros': 1,
                'sha256': 'sha256:${'a' * 64}',
              },
            },
            'createdAt': now.toIso8601String(),
            'requestExpiresAt': now.add(const Duration(hours: 2)).toIso8601String(),
            'fields': [ref.toJson()],
            'state': 'approved',
            'credentialApproved': true,
            'approvedFields': [ref.toJson()],
            'credentialExpiresAt': now.add(const Duration(hours: 2)).toIso8601String(),
            'fieldExpiresAt': now.add(const Duration(hours: 2)).toIso8601String(),
            'executionId': null,
            'attemptConsumed': false,
            'invalidatedCode': null,
            'credentialName': c.name,
            'decidedAt': now.toIso8601String(),
            'revokedAt': null,
            'attemptedAt': null,
          });
          await repo.commitCredentialRuntime(
            [archived],
            const [],
            fieldGrant: GrantHistory(
              id: 'archived-field-grant-1',
              requestId: archived.id,
              sessionId: 'archived-session-1',
              chatLabel: '部署北辰文档站',
              purpose: archived.purpose,
              approvedAt: now,
              expiresAt: now.add(const Duration(hours: 2)),
              fields: [
                RecordedField(
                  item.id,
                  item.fields.single.id,
                  item.name,
                  item.fields.single.name,
                ),
              ],
              itemVersions: {item.id: item.version},
              itemSnapshots: {item.id: informationSnapshotId(item)},
              events: [GrantEvent(GrantEventKind.approved, now)],
            ),
          );
          await tester.pumpWidget(InformationApp(service: service, port: 0));
          await tester.pumpAndSettle();
          await tester.tap(find.byKey(const ValueKey('nav-3')));
          await tester.pumpAndSettle();
          expect(
            find.byKey(ValueKey('history-entry-${archived.id}')),
            findsOneWidget,
          );
          expect(find.text('1 条记录'), findsOneWidget);
          expect(find.text('文档站发布 Token'), findsOneWidget);
          expect(find.text('秘密值 → 环境变量'), findsOneWidget);
          expect(find.text('GH_TOKEN'), findsOneWidget);
          expect(find.text('同时批准读取的连接字段'), findsOneWidget);
          expect(find.textContaining('synthetic-token'), findsNothing);
          expect(tester.takeException(), isNull);
        } finally {
          await tester.pumpWidget(const SizedBox());
          await service.close();
        }
      });
    },
  );
}
