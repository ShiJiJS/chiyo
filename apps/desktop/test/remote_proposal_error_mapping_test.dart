import 'package:flutter_test/flutter_test.dart';
import 'package:info_desktop/workspace/proposals_controller.dart';
import 'package:info_desktop/workspace/remote_workspace_proposals.dart';
import 'package:info_desktop/workspace/workspace_source.dart';
import 'package:info_remote/owner_client.dart';
import 'package:info_workspace/proposal_transport.dart';
import 'package:info_workspace/workspace_transport.dart';

class _StubTransport implements OwnerTransport {
  _StubTransport(this.detail);
  final WorkspaceProposalDetail detail;
  String? nextDecisionError;

  @override
  Future<Map<String, dynamic>> request(
    String method,
    String path, [
    Object? body,
  ]) async {
    if (method == 'POST' && path == '/v1/owner/proposals/query') {
      return proposalResultsToJson(
        WorkspaceProposalResults(
          items: [detail.summary],
          total: 1,
          pending: 1,
          offset: 0,
          selection: detail.summary.id,
          selectionIndex: 0,
        ),
      );
    }
    if (method == 'GET' && path == '/v1/owner/proposals/catalog') {
      return workspaceCatalogToJson(
        WorkspaceCatalog(
          directories: const [],
          tags: const [],
          types: const [],
        ),
      );
    }
    if (method == 'GET' &&
        path == '/v1/owner/proposals/${Uri.encodeComponent(detail.summary.id)}') {
      return proposalDetailToJson(detail);
    }
    if (method == 'POST' && path == '/v1/owner/proposals/decisions') {
      throw RemoteFailure(nextDecisionError ?? 'proposal_reference_unavailable');
    }
    throw const RemoteFailure('not_found');
  }
}

WorkspaceProposalDetail _sampleDetail() {
  const ref = WorkspaceRecordRef(WorkspaceRecordKind.information, 'item-1');
  final record = WorkspaceRecordSummary(
    ref: ref,
    name: '飞牛下载配置',
    description: '测试描述',
    type: const WorkspaceType('document', '文档', 'book'),
    updatedAt: DateTime.utc(2026, 12, 19),
  );
  final before = WorkspaceDetail(
    record: record,
    version: 3,
    definition: const {
      'id': 'document',
      'name': '文档',
      'fields': [
        {'key': 'body', 'label': '正文', 'type': 'multiline'},
      ],
      'relations': [
        {'key': 'related', 'label': '关联资料', 'targetTemplates': []},
      ],
    },
    values: const {'body': 'OLD'},
    fieldIds: const {'body': 'f-body'},
  );
  final proposed = WorkspaceDetail(
    record: record,
    version: 4,
    definition: before.definition,
    values: const {'body': 'NEW'},
    fieldIds: before.fieldIds,
  );
  final base = WorkspaceProposalDetail(
    summary: WorkspaceProposalSummary(
      id: 'prop-1',
      title: '更新配置',
      kind: WorkspaceProposalKind.modification,
      status: WorkspaceProposalStatus.pending,
      pending: true,
      version: 1,
      at: DateTime.utc(2026, 12, 19),
      agentClaim: 'TestAgent',
      chatClaim: 'chat-1',
      purpose: '测试错误码映射',
      itemCount: 1,
    ),
    reviewToken: '',
    items: [
      WorkspaceProposalItem(
        id: 'item-1',
        proposed: proposed,
        before: before,
        beforeState: WorkspaceProposalBeforeState.available,
        changes: [
          WorkspaceProposalFieldChange(
            intent: WorkspaceProposalFieldIntent.correct,
            key: 'body',
            label: '正文',
            fieldId: 'f-body',
            before: 'OLD',
            after: 'NEW',
            beforeAvailable: true,
          ),
        ],
      ),
    ],
    currentTargetRef: ref,
    currentAvailable: true,
  );
  return WorkspaceProposalDetail(
    summary: base.summary,
    reviewToken: base.snapshotDigest,
    items: base.items,
    currentTargetRef: base.currentTargetRef,
    currentAvailable: base.currentAvailable,
  );
}

void main() {
  test(
    'deterministic 409 proposal failures do not freeze ProposalsController as unknown_outcome',
    () async {
      final detail = _sampleDetail();
      final transport = _StubTransport(detail);
      final source = RemoteWorkspaceProposals(transport, changed: () {});
      final controller = ProposalsController(source, const Stream.empty());
      addTearDown(controller.dispose);

      await controller.load();
      expect(controller.detail, isNotNull);
      expect(controller.canConfirm, isTrue);

      for (final code in const [
        'proposal_reference_unavailable',
        'invalid_proposal',
        'invalid_reference',
        'attachment_capacity_exceeded',
        'upload_unavailable',
      ]) {
        transport.nextDecisionError = code;
        await controller.decide(WorkspaceProposalAction.confirm);
        expect(controller.writeFailure?.code, code);
        expect(controller.uncertain, isFalse, reason: '$code must not be uncertain');
        expect(controller.frozen, isFalse, reason: '$code must not freeze UI');
        expect(controller.canEdit, isTrue);
        expect(controller.canReject, isTrue);
        expect(controller.canConfirm, isTrue);
      }

      // Genuine transport / server-unknown failures still freeze as unknown_outcome.
      transport.nextDecisionError = 'server_timeout';
      await controller.decide(WorkspaceProposalAction.confirm);
      expect(controller.writeFailure?.code, 'unknown_outcome');
      expect(controller.uncertain, isTrue);
      expect(controller.frozen, isTrue);
    },
  );
}
