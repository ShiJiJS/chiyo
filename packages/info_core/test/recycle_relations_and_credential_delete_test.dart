import 'package:info_core/info_core.dart';
import 'package:test/test.dart';
import 'fixtures/credential_import_fixture.dart';

void main() {
  late MemoryInformationRepository repo;
  late InformationService service;
  late String session;

  setUp(() {
    repo = MemoryInformationRepository();
    service = InformationService(repository: repo);
    configureCredentialImports(service);
    session = service.agent.openSession('关联清理与凭据删除测试');
  });

  tearDown(() => service.close());

  Future<({InformationItem a, InformationItem b, ManagedCredential cred})>
  seedLinkedRecords({String? bDirectoryId}) async {
    final importId = await service.agent.submitImport(session, [
      ImportItemInput(
        '资料A',
        '保留项',
        const [],
        key: 'a',
        templateId: 'note',
        templateVersion: '1',
        templateDigest: 'a' * 64,
        values: const {'body': 'BODY-A'},
        pendingRelations: {
          'related': [
            ImportPendingReference('information', 'b'),
            ImportPendingReference('credential', 'cred'),
          ],
        },
      ),
      ImportItemInput(
        '资料B',
        '待删项',
        const [],
        key: 'b',
        directoryId: bDirectoryId,
        templateId: 'note',
        templateVersion: '1',
        templateDigest: 'a' * 64,
        values: const {'body': 'BODY-B'},
        pendingRelations: {
          'related': [ImportPendingReference('information', 'a')],
        },
      ),
      ImportItemInput(
        '托管凭据C',
        '测试凭据',
        const [],
        key: 'cred',
        templateId: 'credential.token',
        templateVersion: '1',
        templateDigest: 'c' * 64,
        credential: CredentialImportInput.agentString('PRIVATE-SECRET-C'),
        pendingRelations: {
          'related': [
            ImportPendingReference('information', 'a'),
            ImportPendingReference('information', 'b'),
          ],
        },
      ),
    ]);
    final p = service.owner.importProposals.singleWhere(
      (x) => x.id == importId,
    );
    await service.owner.confirmImport(importId, p.version, p.items);
    final a = service.owner.information.singleWhere((i) => i.name == '资料A');
    final b = service.owner.information.singleWhere((i) => i.name == '资料B');
    final cred = service.owner.credentials.singleWhere(
      (c) => c.name == '托管凭据C',
    );
    return (a: a, b: b, cred: cred);
  }

  test(
    'recycling an information item strips references from active items and credentials without bumping their versions and preserves restore',
    () async {
      final seeded = await seedLinkedRecords();
      final aVersionBefore = seeded.a.version;
      final credRevisionBefore = seeded.cred.revision;

      final entry = await service.owner.deleteInformation(
        seeded.b.id,
        seeded.b.version,
      );

      final aAfter = service.owner.information.singleWhere(
        (i) => i.id == seeded.a.id,
      );
      expect(aAfter.version, aVersionBefore);
      expect(
        aAfter.layout!.relations['related'],
        [InformationRelationRef('credential', seeded.cred.id)],
      );

      final credAfter = service.owner.credentials.singleWhere(
        (c) => c.id == seeded.cred.id,
      );
      expect(credAfter.revision, credRevisionBefore);
      expect(credAfter.linkedItemIds, [seeded.a.id]);
      expect(
        credAfter.template!.relations['related'],
        [InformationRelationRef('information', seeded.a.id)],
      );

      final restoredB = await service.owner.restoreRecycled(entry.id);
      expect(restoredB.id, seeded.b.id);
      expect(restoredB.version, greaterThan(seeded.b.version));
    },
  );

  test(
    'batch library recycle strips relations from outside active records without version bump',
    () async {
      final dir = await service.owner.createDirectory('临时目录');
      final seeded = await seedLinkedRecords(bDirectoryId: dir.id);
      expect(seeded.b.directoryId, dir.id);

      final aVersionBefore = seeded.a.version;
      final credRevisionBefore = seeded.cred.revision;

      final selection = LibraryRecycleSelection(directoryIds: [dir.id]);
      final preview = await service.owner.previewLibraryRecycle(selection);
      await service.owner.recycleLibrarySelection(
        'batch-recycle-1',
        selection,
        preview.token,
      );

      final aAfter = service.owner.information.singleWhere(
        (i) => i.id == seeded.a.id,
      );
      expect(aAfter.version, aVersionBefore);
      expect(
        aAfter.layout!.relations['related'],
        [InformationRelationRef('credential', seeded.cred.id)],
      );

      final credAfter = service.owner.credentials.singleWhere(
        (c) => c.id == seeded.cred.id,
      );
      expect(credAfter.revision, credRevisionBefore);
      expect(credAfter.linkedItemIds, [seeded.a.id]);
    },
  );

  test(
    'confirmUpdate strips inherited dangling relations while still rejecting newly introduced invalid references',
    () async {
      final seeded = await seedLinkedRecords();
      // Simulate historical dangling relation persisted prior to this fix.
      final withDangling = InformationItem(
        seeded.a.id,
        seeded.a.name,
        seeded.a.description,
        seeded.a.version,
        seeded.a.fields,
        directoryId: seeded.a.directoryId,
        tagIds: seeded.a.tagIds,
        layout: InformationLayout(
          typeId: seeded.a.layout!.typeId,
          snapshot: seeded.a.layout!.snapshot,
          fieldIds: seeded.a.layout!.fieldIds,
          relations: {
            'related': [
              InformationRelationRef('information', seeded.b.id),
              InformationRelationRef('information', 'deleted-legacy-id'),
            ],
          },
        ),
        createdAt: seeded.a.createdAt,
        modifiedAt: seeded.a.modifiedAt,
      );
      await repo.save(withDangling);

      // Update proposal that does not touch relations (owner review forwards inherited relations).
      final updateId = await service.agent.submitUpdate(
        session,
        UpdateInput(
          seeded.a.id,
          seeded.a.version,
          const [],
          name: seeded.a.name,
          description: '更新描述',
          templateId: 'note',
          templateVersion: '1',
          templateDigest: 'a' * 64,
          values: const {'body': 'UPDATED-BODY-A'},
        ),
        title: '更新资料A',
        agentName: 'TestAgent',
        purpose: '更新正文',
        externalChatId: 'chat-1',
      );
      final p = service.owner.updateProposals.singleWhere(
        (x) => x.id == updateId,
      );
      // Confirm with review carrying inherited dangling relation -> auto-stripped and succeeds.
      final receipt = await service.owner.confirmUpdate(
        updateId,
        p.version,
        review: UpdateReview(
          UpdateInput(
            seeded.a.id,
            seeded.a.version,
            const [],
            name: seeded.a.name,
            description: '更新描述',
            templateId: 'note',
            templateVersion: '1',
            templateDigest: 'a' * 64,
            values: const {'body': 'UPDATED-BODY-A'},
            relations: {
              'related': [
                InformationRelationRef('information', seeded.b.id),
                InformationRelationRef('information', 'deleted-legacy-id'),
              ],
            },
          ),
        ),
      );
      expect(receipt, isNotNull);
      final updatedA = service.owner.information.singleWhere(
        (i) => i.id == seeded.a.id,
      );
      expect(updatedA.fields.single.value, 'UPDATED-BODY-A');
      expect(
        updatedA.layout!.relations['related'],
        [InformationRelationRef('information', seeded.b.id)],
      );

      // Newly introduced missing reference MUST still fail with proposal_reference_unavailable.
      final badUpdateId = await service.agent.submitUpdate(
        session,
        UpdateInput(
          seeded.a.id,
          updatedA.version,
          const [],
          name: updatedA.name,
          description: '新增无效关联',
          templateId: 'note',
          templateVersion: '1',
          templateDigest: 'a' * 64,
          values: const {'body': 'UPDATED-BODY-A-2'},
          relations: {
            'related': [
              InformationRelationRef('information', 'brand-new-missing-id'),
            ],
          },
        ),
        title: '带新无效关联的更新',
        agentName: 'TestAgent',
        purpose: '验证拦截',
        externalChatId: 'chat-1',
      );
      final badP = service.owner.updateProposals.singleWhere(
        (x) => x.id == badUpdateId,
      );
      await expectLater(
        service.owner.confirmUpdate(badUpdateId, badP.version),
        throwsA(
          isA<AccessFailure>().having(
            (e) => e.status,
            'status',
            'proposal_reference_unavailable',
          ),
        ),
      );
    },
  );

  test(
    'delete proposal supports managed credentials with or without explicit recordKind, cleans relations, and preserves credential restore',
    () async {
      final seeded = await seedLinkedRecords();
      final aVersionBefore = seeded.a.version;

      // Reject credential delete with fieldId.
      expect(
        () => service.agent.checkProposal(session, 'delete', {
          'title': '非法字段删凭据',
          'agentName': 'TestAgent',
          'purpose': '测试拦截',
          'externalChatId': 'chat-1',
          'itemId': seeded.cred.id,
          'baseVersion': seeded.cred.version,
          'fieldId': 'f1',
          'recordKind': 'credential',
        }),
        throwsA(
          isA<AccessFailure>().having(
            (e) => e.status,
            'status',
            'invalid_proposal',
          ),
        ),
      );

      // Submit without recordKind (auto-detected as credential).
      final checkRes = service.agent.checkProposal(session, 'delete', {
        'title': '删除旧凭据',
        'agentName': 'TestAgent',
        'purpose': '凭据已退役',
        'externalChatId': 'chat-1',
        'itemId': seeded.cred.id,
        'baseVersion': seeded.cred.version,
      });
      expect(checkRes['status'], 'ok');

      final proposalId = await service.agent.submitDelete(
        session,
        seeded.cred.id,
        seeded.cred.version,
        title: '删除旧凭据',
        agentName: 'TestAgent',
        purpose: '凭据已退役',
        externalChatId: 'chat-1',
        operationId: 'del-cred-auto',
      );

      // Must appear as pending (not conflicted).
      final page = service.owner.queryProposals(
        filter: ProposalFilter.pending,
        kind: ProposalKind.deletion,
      );
      final entry = page.entries.singleWhere((e) => e.id == proposalId);
      expect(entry.status, ProposalStatus.pending);
      expect(service.owner.previewDeleteCredential(proposalId).id, seeded.cred.id);

      // Confirm deletion proposal -> credential recycled, referencing item relation removed without version bump.
      await service.owner.confirmDeleteProposal(proposalId, 1);

      expect(service.owner.credentials, isEmpty);
      expect(service.owner.recycledCredentials.single.id, seeded.cred.id);

      final aAfter = service.owner.information.singleWhere(
        (i) => i.id == seeded.a.id,
      );
      expect(aAfter.version, aVersionBefore);
      expect(
        aAfter.layout!.relations['related'],
        [InformationRelationRef('information', seeded.b.id)],
      );

      final finished = service.owner.deleteProposals.singleWhere(
        (p) => p.id == proposalId,
      );
      expect(finished.state, DeleteProposalState.confirmed);
      expect(finished.confirmedKind, 'credential');
      expect(finished.confirmedVersion, seeded.cred.revision + 1);
      expect(
        finished.entryId,
        'credential_${seeded.cred.id}_${seeded.cred.revision + 1}',
      );

      // Restoring recycled credential still works cleanly.
      final restored = await service.owner.restoreCredential(seeded.cred.id);
      expect(restored.deletedAt, isNull);
      expect(service.owner.credentials.single.id, seeded.cred.id);
    },
  );
}
