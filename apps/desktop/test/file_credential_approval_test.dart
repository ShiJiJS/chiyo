import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:info_core/info_core.dart';
import 'dart:io';
import 'package:info_desktop/main.dart';
import 'support/file_approval_fixture.dart';

void main() {
  testWidgets(
    'program_file receipt retries only cleanup and preserves the failed operation record',
    (tester) async {
      tester.view.physicalSize = const Size(1440, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final fixture = (await tester.runAsync(
        () => fileApprovalFixture(),
      ))!;
      final service = fixture.$1;
      addTearDown(service.close);
      final material = (await tester.runAsync(() async {
        await service.owner.decideCredentialUse(
          fixture.$3.id,
          approveCredential: true,
        );
        final claim = await service.agent.beginCredentialUseOperation(
          fixture.$2,
          CredentialOperationInput.fromJson({
            'protocolVersion': 2,
            'command': 'run-use',
            'requestId': fixture.$3.id,
            'operationId': 'file-approval-op-1',
            'launch': fixture.$3.toRequestInputJson()['launch'],
          }),
        );
        final material = claim.material!;
        await service.agent.reportCredentialExecution(
          CredentialExecutionReport(
            executionId: material.executionId,
            executionCapability: material.executionCapability,
            state: 'prepare_failed',
            errorCode: 'material_prepare_failed',
            finishedAt: DateTime.now().toUtc(),
          ),
        );
        return material;
      }))!;
      addTearDown(() async {
        await service.owner.cleanupCredentialExecution(material.executionId);
      });
      await tester.pumpWidget(InformationApp(service: service, port: 0));
      await tester.pumpAndSettle();
      expect(find.text('程序参数或环境变量中的文件路径'), findsOneWidget);
      expect(find.textContaining('GH_TOKEN'), findsNothing);
      final operations = find.text('查看全部操作 →');
      await tester.ensureVisible(operations);
      await tester.tap(operations);
      await tester.pumpAndSettle();
      final receipt = find.text('查看本次执行记录与清理 →');
      await tester.ensureVisible(receipt);
      await tester.tap(receipt);
      await tester.pumpAndSettle();
      expect(find.text('等待清理'), findsWidgets);
      final cleanup = find.text('核查并重试清理');
      expect(cleanup, findsOneWidget);
      await tester.runAsync(() async {
        await tester.tap(cleanup);
        await Future<void>.delayed(Duration.zero);
      });
      await tester.pumpAndSettle();
      expect(find.text('已清理'), findsWidgets);
      expect(
        await tester.runAsync(
          () => Directory(material.materialLease!.path).exists(),
        ),
        isFalse,
      );
      expect(service.owner.credentialExecutions.single.state, 'prepare_failed');
      expect(
        service.owner.credentialUseRequests.single.attemptConsumed,
        isFalse,
      );
      await tester.pumpWidget(const SizedBox());
    },
  );
  testWidgets(
    'program_file approval identifies the private file argument and disables approvals when credential is disabled',
    (tester) async {
      tester.view.physicalSize = const Size(1440, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final fixture = (await tester.runAsync(
        () => fileApprovalFixture(fileInArgv: true),
      ))!;
      final service = fixture.$1;
      addTearDown(service.close);
      await tester.pumpWidget(InformationApp(service: service, port: 0));
      await tester.pumpAndSettle();
      expect(find.textContaining('文件 · 连接测试服务器'), findsOneWidget);
      expect(find.text('程序参数或环境变量中的文件路径'), findsOneWidget);
      expect(find.text('{{file:ssh_key}}'), findsOneWidget);
      expect(find.textContaining('GH_TOKEN'), findsNothing);
      final details = find.text('查看申请明细 ↗');
      await tester.ensureVisible(details);
      await tester.tap(details);
      await tester.pumpAndSettle();
      expect(find.textContaining('固定获批程序及凭据接收位置'), findsWidgets);
      expect(find.textContaining('SYNTHETIC_UI_KEY'), findsNothing);
      await tester.tap(find.text('返回审批'));
      await tester.pumpAndSettle();
      final cred = service.owner.credential(fixture.$3.credentialId);
      await tester.runAsync(
        () => service.owner.setCredentialEnabled(cred.id, cred.revision, false),
      );
      await tester.pumpWidget(
        InformationApp(key: UniqueKey(), service: service, port: 0),
      );
      await tester.pumpAndSettle();
      expect(find.text('已失效'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    },
  );
}
