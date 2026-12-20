import 'dart:convert';
import 'dart:io';
import 'package:info_cli/chiyo_cli.dart';
import 'package:info_core/info_core.dart';
import 'package:info_remote/owner_client.dart';
import 'package:info_workspace/history_transport.dart';
import 'package:info_workspace/proposal_transport.dart';
import 'package:info_workspace/workspace_source.dart';
import 'package:test/test.dart';
import 'support/device_credential_fixture.dart';

void main() {
  test(
    'credential delete proposal via CLI + OnlineServer recycles credential, cleans SQLite relations without version bump, and survives reopen',
    () async {
      final f = await DeviceCredentialFixture.create();
      addTearDown(f.dispose);

      final endpointDir = Directory('${f.root.path}/endpoint');
      await f.publishEndpoint(endpointDir, index: 0);
      final opened = await f.agents.first.call('/session/start', {
        'agentName': 'Trial Agent',
        'chatLabel': 'Credential deletion trial',
        'externalChatId': 'cred-delete-trial',
      });
      final session = opened['sessionToken'] as String;

      Future<ChiyoRunResult> call(List<String> args) => ChiyoCli(
        environment: {
          'CHIYO_SESSION_TOKEN': session,
          'CHIYO_CONNECTION_DIRECTORY': endpointDir.path,
          'CHIYO_STATE_DIR': '${f.root.path}/state',
        },
      ).run([...args, '--json']);

      // 1. Seed a templated document and a linked credential through normal import proposal.
      final templates = await f.agents.first.call('/templates/catalog', {});
      final list = (templates['templates'] as List).cast<Map>();
      final docTmpl = list.firstWhere((t) => t['id'] == 'document');
      final credTmpl = list.firstWhere(
        (t) => t['id'] == 'credential.accountPassword',
      );
      final importRes = await f.agents.first.call('/import/submit', {
        'sessionSecret': session,
        'title': '初始化文档与凭据',
        'agentName': 'Trial Agent',
        'purpose': '测试关联与凭据删除',
        'externalChatId': 'cred-delete-trial',
        'submissionVersion': 1,
        'operationId': 'seed-import',
        'items': [
          {
            'key': 'doc1',
            'name': '测试服务器文档',
            'description': '记录配置',
            'templateId': docTmpl['id'],
            'templateVersion': docTmpl['version'],
            'templateDigest': docTmpl['digest'],
            'values': {'bodyFormat': 'plain', 'body': 'INITIAL-BODY'},
            'relations': {
              'related': [
                {'kind': 'credential', 'itemKey': 'cred1'},
              ],
            },
          },
          {
            'key': 'cred1',
            'name': '旧软路由登录密码',
            'description': '待删除测试凭据',
            'templateId': credTmpl['id'],
            'templateVersion': credTmpl['version'],
            'templateDigest': credTmpl['digest'],
            'credential': {
              'source': 'agentString',
              'account': 'root',
              'secret': 'SYNTHETIC-PASS-123',
              'contextExposed': true,
            },
            'relations': {
              'related': [
                {'kind': 'information', 'itemKey': 'doc1'},
              ],
            },
          },
        ],
      });
      expect(importRes['status'], 'pending');
      final importId = importRes['proposalId'] as String;
      final importDetail = proposalDetailFromJson(
        await f.owner.request(
          'GET',
          '/v1/owner/proposals/${Uri.encodeComponent(importId)}',
        ),
      );
      final importChange = WorkspaceProposalChange(
        operationId: 'approve-seed-import',
        proposalId: importId,
        version: importDetail.summary.version,
        reviewToken: importDetail.reviewToken,
        action: WorkspaceProposalAction.confirm,
        reviewed: importDetail.items.map(WorkspaceProposalItemReview.fromItem),
      );
      await f.owner.request(
        'POST',
        '/v1/owner/proposals/decisions',
        proposalChangeToJson(importChange),
      );

      final doc = f.runtime.service.owner.information.single;
      final cred = f.runtime.service.owner.credentials.single;
      expect(
        doc.layout!.relations['related'],
        [InformationRelationRef('credential', cred.id)],
      );

      // 2. Submit credential delete proposal via CLI without recordKind (auto-detected).
      final delFile = File('${f.root.path}/delete-cred.json');
      await delFile.writeAsString(
        jsonEncode({
          'title': '删除旧软路由登录密码',
          'purpose': '设备已退役',
          'itemId': cred.id,
          'baseVersion': cred.version,
        }),
      );
      final check = await call([
        'proposals',
        'check',
        '--kind',
        'delete',
        '--input',
        delFile.path,
      ]);
      expect(check.exitCode, 0, reason: check.render());
      final submit = await call([
        'proposals',
        'submit',
        '--kind',
        'delete',
        '--check',
        (check.output['data'] as Map)['checkId'] as String,
        '--input',
        delFile.path,
        '--operation',
        'del-cred-op',
      ]);
      expect(submit.exitCode, 0, reason: submit.render());
      final data = submit.output['data'] as Map;
      final proposalId = (data['proposalId'] ?? data['requestId']) as String;

      // 3. Owner reads detail and confirms deletion via HTTPS Owner API.
      final detail = proposalDetailFromJson(
        await f.owner.request(
          'GET',
          '/v1/owner/proposals/${Uri.encodeComponent(proposalId)}',
        ),
      );
      expect(detail.summary.status, WorkspaceProposalStatus.pending);
      expect(detail.summary.wholeDeletion, true);
      expect(detail.items.single.before, isNull);
      expect(
        detail.items.single.proposed.record.ref,
        WorkspaceRecordRef(WorkspaceRecordKind.credential, cred.id),
      );

      final change = WorkspaceProposalChange(
        operationId: 'approve-del-cred',
        proposalId: proposalId,
        version: detail.summary.version,
        reviewToken: detail.reviewToken,
        action: WorkspaceProposalAction.confirm,
        reviewed: detail.items.map(WorkspaceProposalItemReview.fromItem),
      );
      final receipt = proposalReceiptFromJson(
        await f.owner.request(
          'POST',
          '/v1/owner/proposals/decisions',
          proposalChangeToJson(change),
        ),
      );
      expect(
        WorkspaceProposalExpectation(detail).check(change, receipt),
        same(receipt),
      );
      expect(
        receipt.records.single.ref,
        WorkspaceRecordRef(WorkspaceRecordKind.credential, cred.id),
      );
      expect(receipt.records.single.entryId, isNotNull);

      // 4. Verify SQLite persistence across reopen: credential is recycled and doc relation is cleared without version bump.
      await f.reopen();
      expect(f.runtime.service.owner.credentials, isEmpty);
      expect(f.runtime.service.owner.recycledCredentials.single.id, cred.id);
      final docAfter = f.runtime.service.owner.information.single;
      expect(docAfter.version, doc.version);
      expect(docAfter.layout!.relations['related'], isEmpty);

      // 5. Credential can still be restored cleanly from recycle bin.
      final recycled = f.runtime.service.owner.recycledCredentials.single;
      final catalogVer = (await f.runtime.service.owner
          .informationClassificationSnapshot()).version;
      final restoreChange = WorkspaceCredentialChange(
        operationId: 'restore-cred-after-del',
        ref: WorkspaceRecordRef(WorkspaceRecordKind.credential, recycled.id),
        expectedRecordVersion: recycled.revision,
        expectedMaterialVersion: recycled.version,
        action: WorkspaceCredentialAction.restoreRecycled,
        entryId: 'credential_${recycled.id}_${recycled.revision}',
        expectedCatalogVersion: catalogVer,
      );
      await f.owner.request(
        'POST',
        '/v1/owner/credentials/changes',
        credentialLifecycleToJson(restoreChange),
      );
      expect(f.runtime.service.owner.credentials.single.id, cred.id);

      // 6. Direct manual credential recycle also cleans relations on referencing info items.
      // Re-attach relation to doc via update proposal, then manually recycle credential.
      final restoredCred = f.runtime.service.owner.credentials.single;
      final relinkRes = await f.agents.first.call('/update/submit', {
        'sessionSecret': session,
        'title': '重新关联凭据',
        'agentName': 'Trial Agent',
        'purpose': '测试手动回收清理关联',
        'externalChatId': 'cred-delete-trial',
        'submissionVersion': 1,
        'operationId': 'relink-doc',
        'update': {
          'itemId': docAfter.id,
          'baseVersion': docAfter.version,
          'name': docAfter.name,
          'description': docAfter.description,
          'templateId': docTmpl['id'],
          'templateVersion': docTmpl['version'],
          'templateDigest': docTmpl['digest'],
          'values': {'bodyFormat': 'plain', 'body': 'BODY-V2'},
          'relations': {
            'related': [
              {'kind': 'credential', 'id': restoredCred.id},
            ],
          },
        },
      });
      final relinkId = relinkRes['proposalId'] as String;
      final relinkDetail = proposalDetailFromJson(
        await f.owner.request(
          'GET',
          '/v1/owner/proposals/${Uri.encodeComponent(relinkId)}',
        ),
      );
      await f.owner.request(
        'POST',
        '/v1/owner/proposals/decisions',
        proposalChangeToJson(
          WorkspaceProposalChange(
            operationId: 'approve-relink',
            proposalId: relinkId,
            version: relinkDetail.summary.version,
            reviewToken: relinkDetail.reviewToken,
            action: WorkspaceProposalAction.confirm,
            reviewed: relinkDetail.items.map(
              WorkspaceProposalItemReview.fromItem,
            ),
          ),
        ),
      );
      final docV2 = f.runtime.service.owner.information.single;
      expect(docV2.layout!.relations['related'], hasLength(1));

      await f.owner.request(
        'POST',
        '/v1/owner/credentials/changes',
        credentialLifecycleToJson(
          WorkspaceCredentialChange(
            operationId: 'manual-recycle-cred',
            ref: WorkspaceRecordRef(
              WorkspaceRecordKind.credential,
              restoredCred.id,
            ),
            expectedRecordVersion: restoredCred.revision,
            expectedMaterialVersion: restoredCred.version,
            action: WorkspaceCredentialAction.recycle,
          ),
        ),
      );
      await f.reopen();
      final docFinal = f.runtime.service.owner.information.single;
      expect(docFinal.version, docV2.version);
      expect(docFinal.layout!.relations['related'], isEmpty);

      // 7. Introducing a brand-new missing reference in update still returns 409 proposal_reference_unavailable.
      final badUpdate = await f.agents.first.call('/update/submit', {
        'sessionSecret': session,
        'title': '无效关联更新',
        'agentName': 'Trial Agent',
        'purpose': '测试拦截新无效关联',
        'externalChatId': 'cred-delete-trial',
        'submissionVersion': 1,
        'operationId': 'bad-rel-update',
        'update': {
          'itemId': docFinal.id,
          'baseVersion': docFinal.version,
          'name': docFinal.name,
          'description': docFinal.description,
          'templateId': docTmpl['id'],
          'templateVersion': docTmpl['version'],
          'templateDigest': docTmpl['digest'],
          'values': {'bodyFormat': 'plain', 'body': 'BODY-V3'},
          'relations': {
            'related': [
              {'kind': 'information', 'id': 'nonexistent-target-id'},
            ],
          },
        },
      });
      final badId = badUpdate['proposalId'] as String;
      final badDetail = proposalDetailFromJson(
        await f.owner.request(
          'GET',
          '/v1/owner/proposals/${Uri.encodeComponent(badId)}',
        ),
      );
      await expectLater(
        f.owner.request(
          'POST',
          '/v1/owner/proposals/decisions',
          proposalChangeToJson(
            WorkspaceProposalChange(
              operationId: 'approve-bad-rel',
              proposalId: badId,
              version: badDetail.summary.version,
              reviewToken: badDetail.reviewToken,
              action: WorkspaceProposalAction.confirm,
              reviewed: badDetail.items.map(
                WorkspaceProposalItemReview.fromItem,
              ),
            ),
          ),
        ),
        throwsA(
          isA<RemoteFailure>().having(
            (e) => e.code,
            'code',
            'proposal_reference_unavailable',
          ),
        ),
      );
    },
  );
}
