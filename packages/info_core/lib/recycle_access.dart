part of 'info_core.dart';

extension AgentDeletes on AgentAccess {
  Future<String> submitDelete(
    String session,
    String itemId,
    int baseVersion, {
    String? fieldId,
    String? recordKind,
    String title = '',
    String agentName = '',
    String purpose = '',
    String externalChatId = '',
    String? operationId,
  }) => _service.owner._serialize(() async {
    _service._requireSession(session);
    if (!validSubmissionMetadata(
      title: title,
      agentName: agentName,
      purpose: purpose,
      externalChatId: externalChatId,
    )) {
      throw const AccessFailure('invalid_submission_metadata');
    }
    final binding = _service._sessionBindings[session];
    if (binding == null) throw const AccessFailure('unauthorized');
    if (itemId.isEmpty ||
        itemId.length > 200 ||
        baseVersion < 1 ||
        (fieldId != null && (fieldId.isEmpty || fieldId.length > 200)) ||
        (recordKind != null &&
            recordKind != 'information' &&
            recordKind != 'credential') ||
        (recordKind == 'credential' && fieldId != null)) {
      throw const AccessFailure('invalid_proposal');
    }
    if (operationId != null &&
        !RegExp(
          r'^[A-Za-z0-9][A-Za-z0-9._:-]{0,127}$',
        ).hasMatch(operationId)) {
      throw const AccessFailure('invalid_operation_id');
    }
    final digest = DeleteProposal.digestFor(
      itemId: itemId,
      baseVersion: baseVersion,
      fieldId: fieldId,
      recordKind: recordKind,
      title: title,
      agentName: agentName,
      purpose: purpose,
      externalChatId: externalChatId,
    );
    if (operationId != null) {
      final previous = _service._repository.deleteProposals
          .where(
            (proposal) =>
                proposal.sessionBinding == binding &&
                proposal.operationId == operationId,
          )
          .firstOrNull;
      if (previous != null) {
        if (previous.submissionDigest != digest) {
          throw const AccessFailure('operation_conflict');
        }
        return previous.id;
      }
      if (!_reserveAgentOperation(
        session,
        operationId,
        'delete-submit',
        digest,
      )) {
        throw const AccessFailure('operation_conflict');
      }
    }
    if (_service._repository.deleteProposals
            .where(
              (p) =>
                  p.sessionBinding == binding &&
                  p.state == DeleteProposalState.pending,
            )
            .length >=
        20) {
      throw const AccessFailure('proposal_limit');
    }
    final proposal = DeleteProposal(
      id: _service._secret(),
      sessionBinding: binding,
      chatLabel: _service._sessions[session]!,
      title: title.trim(),
      agentName: agentName.trim(),
      purpose: purpose.trim(),
      externalChatId: externalChatId.trim(),
      itemId: itemId,
      baseVersion: baseVersion,
      createdAt: _service._clock(),
      fieldId: fieldId,
      recordKind: recordKind,
      operationId: operationId,
      submissionDigest: operationId == null ? null : digest,
    );
    await _service._repository.saveDeleteProposal(proposal);
    return proposal.id;
  });
  Map<String, Object?> deleteStatus(String session, String id) {
    _service._requireSession(session);
    final binding = _service._sessionBindings[session];
    final found = _service._repository.deleteProposals.where(
      (p) => p.id == id && p.sessionBinding == binding,
    );
    if (binding == null || found.isEmpty) {
      throw const AccessFailure('unauthorized');
    }
    return {
      'status': found.single.state.name,
      'proposalId': id,
      if (found.single.operationId != null)
        'operationId': found.single.operationId,
    };
  }

  Map<String, Object?> deleteStatusByOperation(
    String session,
    String operationId,
  ) {
    _service._requireSession(session);
    if (!RegExp(r'^[A-Za-z0-9][A-Za-z0-9._:-]{0,127}$').hasMatch(operationId)) {
      throw const AccessFailure('invalid_operation_id');
    }
    final proposal = _service._repository.deleteProposals
        .where(
          (proposal) =>
              proposal.sessionBinding == _service._sessionBindings[session] &&
              proposal.operationId == operationId,
        )
        .firstOrNull;
    return proposal == null
        ? {'status': 'not_found', 'operationId': operationId}
        : deleteStatus(session, proposal.id);
  }
}

extension OwnerRecycle on OwnerAccess {
  List<DeleteProposal> get deleteProposals =>
      _service._repository.deleteProposals;
  DeleteProposal _deleteProposal(String id) {
    if (_service._closed) throw const AccessFailure('service_unavailable');
    final found = deleteProposals.where((p) => p.id == id);
    if (found.isEmpty) throw const AccessFailure('proposal_changed');
    return found.single;
  }

  ({List<InformationItem> items, List<ManagedCredential> credentials})
  _stripRelationsForRemoval({
    Set<String> informationIds = const {},
    Set<String> credentialIds = const {},
    Set<String> excludeInformationIds = const {},
    Set<String> excludeCredentialIds = const {},
  }) {
    final updatedItems = <InformationItem>[];
    for (final item in information) {
      if (excludeInformationIds.contains(item.id)) continue;
      final layout = item.layout?.withoutRelations(
        informationIds: informationIds,
        credentialIds: credentialIds,
      );
      if (layout != null) {
        updatedItems.add(
          InformationItem(
            item.id,
            item.name,
            item.description,
            item.version,
            item.fields,
            directoryId: item.directoryId,
            tagIds: item.tagIds,
            layout: layout,
            createdAt: item.createdAt,
            modifiedAt: item.modifiedAt,
          ),
        );
      }
    }
    final updatedCredentials = <ManagedCredential>[];
    if (_service._repository is CredentialRepository) {
      for (final c in credentials) {
        if (excludeCredentialIds.contains(c.id)) continue;
        final cleaned = c.withoutRelations(
          informationIds: informationIds,
          credentialIds: credentialIds,
        );
        if (cleaned != null) updatedCredentials.add(cleaned);
      }
    }
    return (items: updatedItems, credentials: updatedCredentials);
  }

  ManagedCredential? _activeDeleteCredential(DeleteProposal proposal) {
    if (proposal.recordKind == 'information' ||
        proposal.fieldId != null ||
        _service._repository is! CredentialRepository) {
      return null;
    }
    return credentials.where((c) => c.id == proposal.itemId).firstOrNull;
  }

  InformationItem previewDelete(String id) {
    final proposal = _deleteProposal(id);
    if (proposal.state != DeleteProposalState.pending) {
      throw const AccessFailure('proposal_changed');
    }
    if (proposal.recordKind == 'credential') {
      throw const AccessFailure('proposal_conflict');
    }
    final found = information.where((i) => i.id == proposal.itemId);
    if (found.isEmpty ||
        found.single.version != proposal.baseVersion ||
        (proposal.fieldId != null &&
            !found.single.fields.any((f) => f.id == proposal.fieldId))) {
      throw const AccessFailure('proposal_conflict');
    }
    return found.single;
  }

  ManagedCredential previewDeleteCredential(String id) {
    final proposal = _deleteProposal(id);
    if (proposal.state != DeleteProposalState.pending) {
      throw const AccessFailure('proposal_changed');
    }
    final found = _activeDeleteCredential(proposal);
    if (found == null || found.version != proposal.baseVersion) {
      throw const AccessFailure('proposal_conflict');
    }
    return found;
  }

  Future<void> confirmDeleteProposal(String id, int proposalVersion) =>
      _serialize(() async {
        final proposal = _deleteProposal(id);
        if (proposal.state == DeleteProposalState.confirmed) return;
        if (proposal.state != DeleteProposalState.pending ||
            proposal.version != proposalVersion) {
          throw const AccessFailure('proposal_changed');
        }
        final isCredential =
            proposal.recordKind == 'credential' ||
            (proposal.recordKind == null &&
                !information.any((i) => i.id == proposal.itemId) &&
                _activeDeleteCredential(proposal) != null);
        if (!isCredential) {
          try {
            previewDelete(id);
            await _deleteInformation(
              proposal.itemId,
              proposal.baseVersion,
              fieldId: proposal.fieldId,
              proposal: proposal,
            );
          } on AccessFailure catch (error) {
            if (error.status == 'proposal_conflict') {
              await _service._repository.saveDeleteProposal(
                proposal.finish(DeleteProposalState.conflicted),
              );
            }
            rethrow;
          }
          return;
        }
        final ManagedCredential target;
        try {
          target = previewDeleteCredential(id);
        } on AccessFailure catch (error) {
          if (error.status == 'proposal_conflict') {
            await _service._repository.saveDeleteProposal(
              proposal.finish(DeleteProposalState.conflicted),
            );
          }
          rethrow;
        }
        final now = _service._clock().toUtc();
        final vault = _vault;
        final next = credentialLifecycleSnapshot(
          old: target,
          materials: vault.credentialMaterials,
          action: CredentialRecordAction.recycle,
          now: now,
          directoryIds: directories.map((d) => d.id).toSet(),
          tagIds: tags.map((t) => t.id).toSet(),
        );
        final cleaned = _stripRelationsForRemoval(
          credentialIds: {target.id},
          excludeCredentialIds: {target.id},
        );
        final cleanedCredsById = {
          for (final c in cleaned.credentials) c.id: c,
        };
        final nextCredentials = [
          for (final value in vault.managedCredentials)
            value.id == target.id
                ? next.credential
                : cleanedCredsById[value.id] ?? value,
        ];
        final entryId = 'credential_${target.id}_${next.credential.revision}';
        await _service._repository.commitCredentialDeleteProposal(
          credentials: nextCredentials,
          materials: next.materials,
          proposal: proposal.finish(
            DeleteProposalState.confirmed,
            entryId: entryId,
            confirmedKind: 'credential',
            confirmedVersion: next.credential.revision,
          ),
          updatedItems: cleaned.items,
        );
      });

  Future<RecycleEntry> confirmDelete(String id, int proposalVersion) =>
      _serialize(() async {
        final proposal = _deleteProposal(id);
        if (proposal.state == DeleteProposalState.confirmed) {
          return _service._repository.recycleEntries.firstWhere(
            (e) => e.id == proposal.entryId,
          );
        }
        if (proposal.state != DeleteProposalState.pending ||
            proposal.version != proposalVersion) {
          throw const AccessFailure('proposal_changed');
        }
        try {
          previewDelete(id);
          return await _deleteInformation(
            proposal.itemId,
            proposal.baseVersion,
            fieldId: proposal.fieldId,
            proposal: proposal,
          );
        } on AccessFailure catch (error) {
          if (error.status == 'proposal_conflict') {
            await _service._repository.saveDeleteProposal(
              proposal.finish(DeleteProposalState.conflicted),
            );
          }
          rethrow;
        }
      });
  Future<void> rejectDelete(String id, int proposalVersion) =>
      _serialize(() async {
        final proposal = _deleteProposal(id);
        if (proposal.state != DeleteProposalState.pending ||
            proposal.version != proposalVersion) {
          throw const AccessFailure('proposal_changed');
        }
        await _service._repository.saveDeleteProposal(
          proposal.finish(DeleteProposalState.rejected),
        );
      });
  List<RecycleEntry> get recycleEntries => _service._repository.recycleEntries
      .where(
        (e) =>
            e.state == RecycleState.available &&
            _service._clock().isBefore(e.expiresAt),
      )
      .toList();
  List<RecycleFact> get recycleFacts => _service._repository.recycleFacts;

  RecycleEntry _recycle(
    InformationItem before,
    InformationItem? after, {
    DateTime? at,
  }) {
    final retained = after?.fields.map((f) => f.id).toSet() ?? <String>{};
    final removed = before.fields
        .where((f) => !retained.contains(f.id))
        .toList();
    final now = at ?? _service._clock();
    return RecycleEntry(
      id: _service._secret(),
      itemId: before.id,
      wholeItem: after == null,
      deletedAt: now,
      expiresAt: now.add(const Duration(days: 30)),
      version: before.version + 1,
      snapshot: InformationItem(
        before.id,
        before.name,
        before.description,
        before.version,
        removed,
        directoryId: before.directoryId,
        tagIds: before.tagIds,
        layout: before.layout,
        createdAt: before.createdAt,
        modifiedAt: before.modifiedAt,
      ),
    );
  }

  RecycleFact _fact(RecycleEntry entry, RecycleFactKind kind, int version) =>
      RecycleFact(
        entry.id,
        entry.itemId,
        entry.snapshot?.fields.map((f) => f.id) ?? const <String>[],
        version,
        kind,
        _service._clock(),
      );
  void _invalidateRemoved(InformationItem before, InformationItem? after) {
    final retained = after?.fields.map((f) => f.id).toSet() ?? <String>{};
    for (final field in before.fields.where((f) => !retained.contains(f.id))) {
      final ref = FieldRef(before.id, field.id);
      for (final request in _service._requests.values) {
        if (request.grant?.fields.contains(ref) ?? false) {
          request.invalidatedFields.add(ref);
        }
      }
    }
    _service._scheduleInformationDeliveryCleanup();
  }

  Future<RecycleEntry> deleteInformation(
    String itemId,
    int expectedVersion, {
    String? fieldId,
  }) => _serialize(
    () => _deleteInformation(itemId, expectedVersion, fieldId: fieldId),
  );
  Future<RecycleEntry> _deleteInformation(
    String itemId,
    int expectedVersion, {
    String? fieldId,
    DeleteProposal? proposal,
    InformationLifecycleCommand? command,
    void Function()? validate,
  }) async {
    if (_service._closed) throw const AccessFailure('service_unavailable');
    final found = information.where((i) => i.id == itemId);
    if (found.isEmpty ||
        found.single.version != expectedVersion ||
        (fieldId != null && !found.single.fields.any((f) => f.id == fieldId))) {
      throw const AccessFailure('proposal_conflict');
    }
    final before = found.single;
    final remaining = before.fields.where((f) => f.id != fieldId).toList();
    final after = fieldId == null
        ? null
        : InformationItem(
            before.id,
            before.name,
            before.description,
            before.version + 1,
            remaining,
            directoryId: before.directoryId,
            tagIds: before.tagIds,
            layout: before.layout,
            createdAt: before.createdAt,
            modifiedAt: _service._clock(),
          );
    final entry = _recycle(before, after);
    final cleaned = after == null
        ? _stripRelationsForRemoval(
            informationIds: {itemId},
            excludeInformationIds: {itemId},
          )
        : (
            items: const <InformationItem>[],
            credentials: const <ManagedCredential>[],
          );
    await _service._repository.commitRecycleChange(
      itemId: itemId,
      item: after,
      previous: InformationRevision(before, _service._clock()),
      entries: [entry],
      facts: [_fact(entry, RecycleFactKind.deleted, entry.version)],
      lifecycleReceipt: command == null
          ? null
          : InformationLifecycleReceipt(
              command: command,
              version: entry.version,
              entryId: entry.id,
            ),
      updatedItems: cleaned.items,
      updatedCredentials: cleaned.credentials,
      validate: validate,
      proposal: proposal?.finish(
        DeleteProposalState.confirmed,
        entryId: entry.id,
        confirmedKind: 'information',
        confirmedVersion: entry.version,
      ),
    );
    _invalidateRemoved(before, after);
    return entry;
  }

  Future<InformationItem> restoreRecycled(String id) =>
      _serialize(() => _restoreRecycled(id));
  Future<InformationItem> _restoreRecycled(
    String id, {
    InformationLifecycleCommand? command,
    void Function()? validate,
  }) async {
    if (_service._closed) throw const AccessFailure('service_unavailable');
    await _purgeRecycle();
    final found = recycleEntries.where((e) => e.id == id);
    if (found.isEmpty) throw const AccessFailure('recycle_unavailable');
    final entry = found.single;
    final snapshot = entry.snapshot!;
    final current = information.where((i) => i.id == entry.itemId);
    if ((entry.wholeItem && current.isNotEmpty) ||
        (!entry.wholeItem && current.isEmpty) ||
        (current.isNotEmpty &&
            snapshot.fields.any(
              (f) => current.single.fields.any((c) => c.id == f.id),
            ))) {
      throw const AccessFailure('recycle_conflict');
    }
    final previous = current.isEmpty ? null : current.single;
    final watermark = recycleFacts
        .where((f) => f.itemId == entry.itemId)
        .fold<int>(
          previous?.version ?? entry.version,
          (v, f) => max(v, f.version),
        );
    final source = previous ?? snapshot;
    final restoredIds = {
      for (final f in snapshot.fields) f.id: _service._secret(),
    };
    final restored = InformationItem(
      source.id,
      source.name,
      source.description,
      watermark + 1,
      [
        if (previous != null) ...previous.fields,
        for (final f in snapshot.fields)
          f.withMetadata(id: restoredIds[f.id]!, version: f.version + 1),
      ],
      directoryId: _existingDirectory(source.directoryId),
      tagIds: _existingTags(source.tagIds),
      layout: _existingLayoutRelations(
        source.layout?.restoreBindings(snapshot.layout, restoredIds),
      ),
      createdAt: source.createdAt,
      modifiedAt: _service._clock(),
    );
    if (restored.fields.length > 200) {
      throw const AccessFailure('recycle_conflict');
    }
    await _service._repository.commitRecycleChange(
      itemId: restored.id,
      item: restored,
      previous: previous == null
          ? null
          : InformationRevision(previous, _service._clock()),
      lifecycleReceipt: command == null
          ? null
          : InformationLifecycleReceipt(
              command: command,
              version: restored.version,
              entryId: entry.id,
            ),
      validate: validate,
      entries: [entry.finish(RecycleState.restored)],
      facts: [
        RecycleFact(
          entry.id,
          entry.itemId,
          snapshot.fields.map((f) => f.id),
          restored.version,
          RecycleFactKind.restored,
          _service._clock(),
          restoredFieldIds: restoredIds,
        ),
      ],
    );
    return restored;
  }

  Future<void> purgeRecycle() => _serialize(_purgeRecycle);
  Future<void> _purgeRecycle() async {
    if (!serviceAvailable) throw const AccessFailure('service_unavailable');
    // Read afresh after each transaction: a whole-item purge may consume other
    // entries selected by this initial list.
    final ids = _service._repository.recycleEntries
        .where(
          (e) =>
              e.state == RecycleState.available &&
              !_service._clock().isBefore(e.expiresAt),
        )
        .map((e) => e.id)
        .toList();
    for (final id in ids) {
      final entry = _service._repository.recycleEntries
          .where((e) => e.id == id && e.state == RecycleState.available)
          .firstOrNull;
      if (entry != null) await _purgeInformationEntry(entry, expired: true);
    }
  }
}
