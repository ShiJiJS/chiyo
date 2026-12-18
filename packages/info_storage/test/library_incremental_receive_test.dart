import 'dart:io';
import 'dart:convert';

import 'package:info_core/info_core.dart';
import 'package:info_core/library_sync_changes.dart';
import 'package:info_storage/info_storage.dart';
import 'package:sqlite3/sqlite3.dart' as sqlite;
import 'package:test/test.dart';

import 'storage_test.dart' show TestKeyStore;

class _Device {
  _Device(this.root, this.keys, this.repo, this.service)
    : incremental = LibraryIncremental(LibraryReplication(repo));
  final Directory root;
  final TestKeyStore keys;
  final EncryptedInformationRepository repo;
  final InformationService service;
  final LibraryIncremental incremental;
  static Future<_Device> open(
    String root, {
    TestKeyStore? existingKeys,
    DateTime Function()? clock,
  }) async {
    final keys = existingKeys ?? TestKeyStore();
    final repo = await EncryptedInformationRepository.open(
      root,
      keys,
      clock: clock,
    );
    return _Device(
      Directory(root),
      keys,
      repo,
      InformationService(repository: repo, clock: clock),
    );
  }

  Future<List<LibraryIncrementalEntry>> after(int cursor) =>
      service.owner.exportLibrary(() => incremental.after(cursor));
  Future<void> start({LibraryReplicaContents? initial}) => service.owner
      .exportLibrary(() => incremental.start(initialContents: initial));
  Future<LibrarySyncReceipt> receive(LibrarySyncBatch batch) =>
      service.owner.exportLibrary(() => incremental.receive(batch));
  Future<void> close() async {
    await service.close();
    await repo.close();
  }

  sqlite.Database inspect() {
    final db = sqlite.sqlite3.open('${root.path}/library.db');
    db.execute(
      'PRAGMA key = "x\'${keys.key!.map((b) => b.toRadixString(16).padLeft(2, '0')).join()}\'"',
    );
    return db;
  }
}

class _Pair {
  _Pair(this.root, this.a, this.b, this.initial);
  final Directory root;
  final _Device a, b;
  final InformationItem initial;
  static Future<_Pair> create({DateTime Function()? clock}) async {
    final root = await Directory.systemTemp.createTemp('sync-receive-');
    final a = await _Device.open('${root.path}/a', clock: clock);
    final b = await _Device.open('${root.path}/b', clock: clock);
    final initial = await a.service.owner.createInformation('共同的初始资料', '', [
      const FieldInput('正文', '', 'SYNTHETIC_BASE'),
    ]);
    await a.start();
    final prepared = await a.service.owner.exportLibrary(
      () => a.incremental.exportInitialWithBaseline(
        '${root.path}/initial.encrypted',
      ),
    );
    await b.service.owner.restoreLibrary(
      () => b.incremental.installInitialWithBaseline(
        path: '${root.path}/initial.encrypted',
        transferKey: prepared.initial.transferKey,
        operationId: 'receive-baseline',
        transfer: prepared.initial.transfer,
        baseline: prepared.baseline,
        expectedSourceReplicaId: prepared.baseline.sourceReplicaId,
      ),
    );
    return _Pair(root, a, b, initial);
  }

  Future<void> close() async {
    await a.close();
    await b.close();
    await root.delete(recursive: true);
  }
}

Future<LibrarySyncReceipt> transfer(
  _Device source,
  _Device target,
  LibrarySyncBatch batch,
) async {
  final archive = File(
    '${source.root.path}/transfer-${batch.operationId}.encrypted',
  );
  try {
    final prepared = await source.service.owner.exportLibrary(
      () => source.incremental.exportDelta(
        archive.path,
        sourceReplicaId: batch.sourceReplicaId,
        operationId: batch.operationId,
      ),
    );
    final before = target.service.owner.information.length;
    await expectLater(
      target.service.owner.exportLibrary(
        () => target.incremental.installDelta(
          path: archive.path,
          transferKey:
              'aim-recovery-v1:${base64Url.encode(List.filled(32, 17))}',
          transfer: prepared.transfer,
        ),
      ),
      throwsA(isA<Exception>()),
    );
    expect(target.service.owner.information, hasLength(before));
    final receipt = await target.service.owner.exportLibrary(
      () => target.incremental.installDelta(
        path: archive.path,
        transferKey: prepared.transferKey,
        transfer: prepared.transfer,
      ),
    );
    await archive.delete();
    final replayed = await target.service.owner.exportLibrary(
      () => target.incremental.installDelta(
        path: archive.path,
        transferKey: prepared.transferKey,
        transfer: prepared.transfer,
      ),
    );
    expect(replayed.toJson(), receipt.toJson());
    await expectLater(
      target.service.owner.exportLibrary(
        () => target.incremental.installDelta(
          path: archive.path,
          transferKey: prepared.transferKey,
          transfer: LibraryDeltaTransfer(
            archive: prepared.transfer.archive,
            sourceReplicaId: prepared.transfer.sourceReplicaId,
            operationId: prepared.transfer.operationId,
            sequence: prepared.transfer.sequence + 1,
          ),
        ),
      ),
      throwsA(
        isA<StorageFailure>().having(
          (e) => e.code,
          'code',
          'sync_operation_conflict',
        ),
      ),
    );
    return receipt;
  } finally {
    if (await archive.exists()) await archive.delete();
  }
}

void main() {
  for (final reveal in [true, false]) {
    test(
      'new credential ${reveal ? 'reveal' : 'program'} history survives initial and delta sync, restart, and ordinary edits',
      () async {
        final pair = await _Pair.create();
        _Device? reopenedA, reopenedB, third;
        try {
          final owner = pair.a.service.owner;
          var credential = await owner.createStringCredential(
            name: 'Synthetic sync credential',
            publicPurpose: '',
            secret: 'SYNTHETIC_SYNC_CREDENTIAL',
          );
          credential = await owner.updateCredentialMetadata(
            credential.id,
            credential.revision,
            name: credential.name,
            publicPurpose: '',
            privateNote: '',
            suggestedBinding: 'TOKEN',
            discoverable: true,
          );
          final session = pair.a.service.agent.openSession(
            'Synthetic credential sync',
          );
          final request = reveal
              ? await pair.a.service.agent.requestCredentialReveal(
                  session,
                  CredentialRevealInput.fromJson({
                    'protocolVersion': 2,
                    'command': 'request-reveal',
                    'credentialId': credential.id,
                    'version': credential.version,
                    'purpose': 'Synthetic fallback',
                    'fallbackReason': 'Synthetic unavailable target',
                  }),
                )
              : await pair.a.service.agent.requestCredentialUse(
                  session,
                  CredentialUseInput.fromJson({
                    'protocolVersion': 2,
                    'command': 'request-use',
                    'purpose': 'Synthetic program',
                    'credentials': [
                      {
                        'alias': 'token',
                        'credentialId': credential.id,
                        'version': credential.version,
                      },
                    ],
                    'launch': {
                      'receiver': 'program_stdin',
                      'executable': Platform.resolvedExecutable,
                      'argv': ['synthetic'],
                      'cwd': Directory.current.path,
                      'env': <String, dynamic>{},
                      'stdin': {'secret': 'token'},
                    },
                  }),
                );
          await owner.decideCredentialUse(request.id, approveCredential: true);
          if (reveal)
            await pair.a.service.agent.readCredentialReveal(
              session,
              request.id,
              'synthetic-read',
            );
          final contents = await owner.exportLibrary(
            () => LibraryReplication(pair.a.repo).snapshotContents(),
          );
          contents.validate(DateTime.now().toUtc());
          final entries = await pair.a.after(0);
          expect(entries, isNotEmpty);
          for (final entry in entries) {
            expect(
              (await transfer(pair.a, pair.b, entry.batch)).conflict,
              isFalse,
            );
          }
          expect(pair.b.repo.credentialUseRequests.single.isReveal, reveal);
          expect(
            pair.b.service.owner.credentialGrantState(
              pair.b.repo.credentialUseRequests.single,
            ),
            isNot('available'),
          );
          final native = pair.b.inspect();
          try {
            expect(
              native.select('PRAGMA user_version').single.values.single,
              64,
            );
            expect(
              native
                  .select('SELECT version FROM library_format')
                  .single['version'],
              64,
            );
          } finally {
            native.close();
          }
          // A complete initial archive has the same new content discriminator.
          third = await _Device.open('${pair.root.path}/third');
          final path = '${pair.root.path}/new-credential-initial.encrypted';
          final initial = await owner.exportLibrary(
            () => pair.a.incremental.exportInitialWithBaseline(path),
          );
          expect(initial.initial.transfer.contentFormat, 27);
          await third.service.owner.restoreLibrary(
            () => third!.incremental.installInitialWithBaseline(
              path: path,
              transferKey: initial.initial.transferKey,
              operationId: 'new-credential-initial',
              transfer: initial.initial.transfer,
              baseline: initial.baseline,
              expectedSourceReplicaId: initial.baseline.sourceReplicaId,
            ),
          );
          expect(third.repo.credentialUseRequests.single.isReveal, reveal);
          await pair.a.close();
          await pair.b.close();
          reopenedA = await _Device.open(
            pair.a.root.path,
            existingKeys: pair.a.keys,
          );
          reopenedB = await _Device.open(
            pair.b.root.path,
            existingKeys: pair.b.keys,
          );
          await reopenedA.start();
          await reopenedB.start();
          expect(
            reopenedB.repo.credentialUseRequests.single.restoredAt,
            isNotNull,
          );
          final ref = FieldRef(pair.initial.id, pair.initial.fields.single.id);
          await reopenedA.service.owner.correctValue(
            ref,
            'SYNTHETIC_AFTER_RESTART',
          );
          final later = await reopenedA.after(entries.last.cursor);
          expect(later, isNotEmpty);
          for (final entry in later) {
            expect(
              (await transfer(reopenedA, reopenedB, entry.batch)).conflict,
              isFalse,
            );
          }
          expect(
            reopenedB.repo.items.single.fields.single.value,
            'SYNTHETIC_AFTER_RESTART',
          );
        } finally {
          await third?.close();
          await reopenedA?.close();
          await reopenedB?.close();
          await pair.close();
        }
      },
    );
  }

  test(
    'a new replica adopts current versions, tombstones and watermark in the initial commit',
    () async {
      final root = await Directory.systemTemp.createTemp('sync-new-replica-');
      final a = await _Device.open('${root.path}/a');
      final b = await _Device.open('${root.path}/b');
      final native = b.inspect();
      try {
        await a.start();
        final item = await a.service.owner.createInformation('已经改过的资料', '', [
          const FieldInput('正文', '', 'SYNTHETIC_ONE'),
        ]);
        final ref = FieldRef(item.id, item.fields.single.id);
        await a.service.owner.correctValue(ref, 'SYNTHETIC_TWO');
        final dir = await a.service.owner.createDirectory('已经删除的目录');
        await a.service.owner.deleteDirectory(dir.id, dir.version);
        final prepared = await a.service.owner.exportLibrary(
          () => a.incremental.exportInitialWithBaseline(
            '${root.path}/initial.encrypted',
          ),
        );
        final baseline = LibrarySyncBaseline.fromJson(
          jsonDecode(jsonEncode(prepared.baseline.toJson())),
        );
        expect(baseline.cursor, greaterThan(0));
        expect(
          baseline.tombstones,
          contains(LibrarySyncKey(LibrarySyncKind.directory, dir.id)),
        );
        await b.start();
        native.execute(
          "CREATE TRIGGER fail_initial_commit BEFORE INSERT ON library_replica_receipts BEGIN SELECT RAISE(ABORT,'synthetic initial failure'); END",
        );
        Future<void> install() => b.service.owner.restoreLibrary(
          () => b.incremental.installInitialWithBaseline(
            path: '${root.path}/initial.encrypted',
            transferKey: prepared.initial.transferKey,
            operationId: 'versioned-initial',
            transfer: prepared.initial.transfer,
            baseline: baseline,
            expectedSourceReplicaId: baseline.sourceReplicaId,
          ),
        );
        await expectLater(install(), throwsA(isA<StorageFailure>()));
        expect(b.repo.items, isEmpty);
        expect(await b.incremental.progress(baseline.sourceReplicaId), 0);
        native.execute('DROP TRIGGER fail_initial_commit');
        await install();
        expect(b.repo.items.single.fields.single.value, 'SYNTHETIC_TWO');
        expect(
          await b.incremental.progress(baseline.sourceReplicaId),
          baseline.cursor,
        );
        final copied = native.select(
          'SELECT version,content FROM library_sync_units WHERE kind=? AND id=?',
          ['directory', dir.id],
        ).single;
        expect(
          copied['version'],
          baseline.versions[LibrarySyncKey(LibrarySyncKind.directory, dir.id)],
        );
        expect(copied['content'], isNull);
        await a.service.owner.correctValue(ref, 'SYNTHETIC_THREE');
        final next = (await a.after(baseline.cursor)).single;
        expect(
          next.batch.changes.single.baseVersion,
          baseline.versions[LibrarySyncKey(
            LibrarySyncKind.information,
            item.id,
          )],
        );
        expect((await b.receive(next.batch)).conflict, false);
        expect(b.repo.items.single.fields.single.value, 'SYNTHETIC_THREE');
        await b.incremental.advanceProgress(
          baseline.sourceReplicaId,
          expected: baseline.cursor,
          next: next.cursor,
        );
        await b.incremental.advanceProgress(
          baseline.sourceReplicaId,
          expected: baseline.cursor,
          next: next.cursor,
        );
        expect(
          await b.incremental.progress(baseline.sourceReplicaId),
          next.cursor,
        );
        await expectLater(
          b.incremental.advanceProgress(
            baseline.sourceReplicaId,
            expected: 0,
            next: next.cursor + 1,
          ),
          throwsA(isA<StorageFailure>()),
        );
      } finally {
        native.close();
        await a.close();
        await b.close();
        await root.delete(recursive: true);
      }
    },
  );

  test(
    'synchronized grant facts stay inactive in SQL and after process restart',
    () async {
      final pair = await _Pair.create();
      _Device? reopened;
      try {
        final ref = FieldRef(pair.initial.id, pair.initial.fields.single.id);
        final session = pair.a.service.agent.openSession('原始授权会话');
        final request = pair.a.service.agent.request(session, '合成历史传输', [ref]);
        pair.a.service.owner.approve(request.id, [ref]);
        final original = pair.a.service.agent.claim(session, request.id);
        for (final entry in await pair.a.after(0)) {
          expect((await pair.b.receive(entry.batch)).conflict, false);
        }
        expect(pair.b.repo.grantHistory, isNotEmpty);
        expect(
          pair.b.repo.grantHistory.every(
            (g) => !g.active && g.restoredAt != null,
          ),
          true,
        );
        final native = pair.b.inspect();
        try {
          for (final row in native.select(
            'SELECT payload FROM grant_history',
          )) {
            expect(
              (jsonDecode(row['payload'] as String) as Map)['restoredAt'],
              isNotNull,
            );
          }
        } finally {
          native.close();
        }
        await pair.b.close();
        reopened = await _Device.open(
          pair.b.root.path,
          existingKeys: pair.b.keys,
        );
        await reopened.start();
        expect(
          reopened.repo.grantHistory.every(
            (g) => !g.active && g.restoredAt != null,
          ),
          true,
        );
        await expectLater(
          reopened.service.agent.read(original.token, ref),
          throwsA(isA<AccessFailure>()),
        );
        expect(
          await pair.a.service.agent.read(original.token, ref),
          'SYNTHETIC_BASE',
        );
      } finally {
        await reopened?.close();
        await pair.close();
      }
    },
  );

  test(
    'a real delta preserves active local approval and a pending proposal',
    () async {
      final pair = await _Pair.create();
      try {
        final owner = pair.a.service.owner;
        final ref = FieldRef(pair.initial.id, pair.initial.fields.single.id);
        final session = pair.a.service.agent.openSession('本机仍有效的聊天');
        final request = pair.a.service.agent.request(session, '合成读取', [ref]);
        owner.approve(request.id, [ref]);
        final token = pair.a.service.agent.claim(session, request.id);
        await pair.a.service.agent.submitImport(session, [
          ImportItemInput('仍待核对的提案', '', [
            const FieldInput('正文', '', 'SYNTHETIC_PENDING'),
          ]),
        ]);
        await pair.b.service.owner.correctValue(ref, 'SYNTHETIC_FROM_B');
        final changes = await pair.b.after(0);
        expect(changes, hasLength(1));
        final receipt = await pair.a.receive(changes.single.batch);
        expect(receipt.conflict, false);
        expect(
          owner.information.single.fields.single.value,
          'SYNTHETIC_FROM_B',
        );
        expect(owner.importProposals.single.state, ImportProposalState.pending);
        expect(
          await pair.a.service.agent.read(token.token, ref),
          'SYNTHETIC_FROM_B',
        );
        // A keeps its own grant fact active; unrelated synchronization is not a
        // backup restore and must not clear the authorization library.
        expect(pair.a.repo.grantHistory.any((g) => g.active), true);
        final stored = pair.a.inspect();
        try {
          expect(
            stored
                .select('SELECT count(*) AS n FROM library_sync_changes')
                .single['n'],
            greaterThanOrEqualTo(0),
          );
          final duplicate = await pair.a.receive(changes.single.batch);
          expect(duplicate.toJson(), receipt.toJson());
        } finally {
          stored.close();
        }
      } finally {
        await pair.close();
      }
    },
  );

  test(
    'both edits are retained as a conflict while another record still applies',
    () async {
      final pair = await _Pair.create();
      try {
        final ref = FieldRef(pair.initial.id, pair.initial.fields.single.id);
        await pair.a.service.owner.correctValue(ref, 'SYNTHETIC_OFFLINE_A');
        await pair.b.service.owner.correctValue(ref, 'SYNTHETIC_ONLINE_B');
        final b = (await pair.b.after(0)).single;
        final first = await pair.a.receive(b.batch);
        expect(first.conflict, true);
        expect(
          pair.a.service.owner.information.single.fields.single.value,
          'SYNTHETIC_OFFLINE_A',
        );
        expect(
          pair.b.service.owner.information.single.fields.single.value,
          'SYNTHETIC_ONLINE_B',
        );
        final native = pair.a.inspect();
        try {
          final stored = native
              .select(
                "SELECT payload,local_candidate FROM library_sync_feed WHERE outcome='conflict'",
              )
              .single;
          expect(stored['payload'], contains('SYNTHETIC_ONLINE_B'));
          expect(stored['local_candidate'], contains('SYNTHETIC_OFFLINE_A'));
        } finally {
          native.close();
        }
        final unrelated = await pair.b.service.owner.createInformation(
          '独立的新资料',
          '',
          [const FieldInput('正文', '', 'SYNTHETIC_INDEPENDENT')],
        );
        final second = (await pair.b.after(b.cursor)).single;
        expect((await pair.a.receive(second.batch)).conflict, false);
        expect(
          pair.a.service.owner.information.any((i) => i.id == unrelated.id),
          true,
        );
        expect((await pair.a.receive(b.batch)).toJson(), first.toJson());
      } finally {
        await pair.close();
      }
    },
  );

  test(
    'lost commit response is reconciled and a failed receipt leaves no partial data',
    () async {
      final pair = await _Pair.create();
      final native = pair.b.inspect();
      try {
        final created = await pair.a.service.owner.createInformation(
          '原子接收',
          '',
          [const FieldInput('正文', '', 'SYNTHETIC_ATOMIC')],
        );
        final batch = (await pair.a.after(0)).single.batch;
        native.execute(
          "CREATE TRIGGER fail_received_receipt BEFORE INSERT ON library_sync_feed BEGIN SELECT RAISE(ABORT,'synthetic receive failure'); END",
        );
        await expectLater(pair.b.receive(batch), throwsA(isA<Exception>()));
        expect(
          pair.b.service.owner.information.any((i) => i.id == created.id),
          false,
        );
        expect(
          native.select('SELECT id FROM information_items WHERE id=?', [
            created.id,
          ]),
          isEmpty,
        );
        native.execute('DROP TRIGGER fail_received_receipt');
        final accepted = await pair.b.receive(batch);
        final cursor = accepted.cursor;
        expect(accepted.conflict, false);
        await pair.b.service.owner.createInformation('之后的本机资料', '', [
          const FieldInput('正文', '', 'SYNTHETIC_LATER'),
        ]);
        final duplicate = await pair.b.receive(batch);
        expect(duplicate.cursor, cursor);
        expect(
          pair.b.service.owner.information.where((i) => i.id == created.id),
          hasLength(1),
        );
        // Incoming SQL writes do not echo into a newly generated local batch.
        final feed = await pair.b.after(0);
        expect(
          feed.where((e) => e.batch.operationId == batch.operationId),
          hasLength(1),
        );
        expect(
          feed.where((e) => e.batch.sourceReplicaId == batch.sourceReplicaId),
          hasLength(1),
        );
      } finally {
        native.close();
        await pair.close();
      }
    },
  );

  test(
    'file originals transfer lazily and original versions remain readable',
    () async {
      final pair = await _Pair.create();
      try {
        Future<InformationItem> file(
          List<int> bytes, [
          InformationItem? old,
        ]) async {
          final input = File('${pair.root.path}/original.bin');
          await input.writeAsBytes(bytes);
          final draft = await pair.a.service.owner.beginInformationFileDraft();
          try {
            final staged = await pair.a.service.owner.stageInformationFile(
              draft,
              input.path,
            );
            return await pair.a.service.owner.commitInformationDraft(
              draft,
              'file-${old?.version ?? 0}',
              InformationDraftInput(
                name: '合成文件',
                description: '',
                itemId: old?.id,
                baseVersion: old?.version,
                fields: [
                  InformationDraftField.stagedFile(
                    '文件',
                    '',
                    staged.id,
                    fieldId: old?.fields.single.id,
                  ),
                ],
              ),
            );
          } finally {
            await pair.a.service.owner.releaseInformationFileDraft(draft);
          }
        }

        final first = await file([1, 2, 3, 4]);
        var cursor = 0;
        for (final entry in await pair.a.after(cursor)) {
          expect((await transfer(pair.a, pair.b, entry.batch)).conflict, false);
          cursor = entry.cursor;
        }
        final second = await file([5, 6, 7], first);
        for (final entry in await pair.a.after(cursor)) {
          expect((await transfer(pair.a, pair.b, entry.batch)).conflict, false);
          cursor = entry.cursor;
        }
        expect(
          await pair.b.repo.readInformationAttachmentChunk(
            first.fields.single.attachment!,
            0,
            4,
          ),
          [1, 2, 3, 4],
        );
        expect(
          await pair.b.repo.readInformationAttachmentChunk(
            second.fields.single.attachment!,
            0,
            3,
          ),
          [5, 6, 7],
        );
        expect(
          pair.b.service.owner.information
              .singleWhere((i) => i.id == first.id)
              .version,
          second.version,
        );
        final projected = await pair.b.service.owner.exportLibrary(
          () => LibraryReplication(pair.b.repo).snapshotContents(),
        );
        projected.validate(DateTime.now().toUtc());
      } finally {
        await pair.close();
      }
    },
  );
  test(
    'owner resolution retains both ordinal-two histories and reconverges with original receipts',
    () async {
      final pair = await _Pair.create();
      try {
        final ref = FieldRef(pair.initial.id, pair.initial.fields.single.id);
        await pair.a.service.owner.correctValue(ref, 'SYNTHETIC_BRANCH_A');
        await pair.b.service.owner.correctValue(ref, 'SYNTHETIC_BRANCH_B');
        final a = (await pair.a.after(0)).single;
        final b = (await pair.b.after(0)).single;
        final rejectedB = await pair.a.receive(b.batch);
        final rejectedA = await pair.b.receive(a.batch);
        expect(rejectedA.conflict && rejectedB.conflict, true);
        final review = (await pair.a.incremental.conflicts()).single;
        final choice = await pair.a.service.owner.exportLibrary(
          () => pair.a.incremental.resolveConflict(
            cursor: review['cursor'] as int,
            token: review['token'] as String,
            useIncoming: true,
            operationId: 'choose-branch-b',
          ),
        );
        expect(choice.conflict, false);
        expect(pair.a.repo.items.single.version, 3);
        expect(
          pair.a.repo.items.single.fields.single.value,
          'SYNTHETIC_BRANCH_B',
        );
        final resolution = (await pair.a.after(a.cursor)).single.batch;
        expect((await pair.b.receive(resolution)).conflict, false);
        for (final device in [pair.a, pair.b]) {
          expect((await device.incremental.status()).conflicts, 0);
          final histories = await device.service.owner.revisionsFor(
            pair.initial.id,
          );
          final twos = histories.where((r) => r.item.version == 2).toList();
          expect(twos.map((r) => r.item.fields.single.value).toSet(), {
            'SYNTHETIC_BRANCH_A',
            'SYNTHETIC_BRANCH_B',
          });
          await expectLater(
            Future.sync(
              () => device.service.owner.previewRevision(pair.initial.id, 2, 3),
            ),
            throwsA(isA<AccessFailure>()),
          );
          final exact = device.service.owner.previewRevision(
            pair.initial.id,
            2,
            3,
            snapshotId: informationSnapshotId(twos.first.item),
          );
          expect(
            exact.revision.item.fields.single.value,
            twos.first.item.fields.single.value,
          );
        }
        expect((await pair.a.receive(b.batch)).toJson(), rejectedB.toJson());
        expect((await pair.b.receive(a.batch)).toJson(), rejectedA.toJson());
        expect(
          (await pair.a.incremental.resolveConflict(
            cursor: review['cursor'] as int,
            token: review['token'] as String,
            useIncoming: true,
            operationId: 'choose-branch-b',
          )).toJson(),
          choice.toJson(),
        );
        await expectLater(
          pair.a.incremental.resolveConflict(
            cursor: review['cursor'] as int,
            token: review['token'] as String,
            useIncoming: false,
            operationId: 'choose-branch-b',
          ),
          throwsA(isA<StorageFailure>()),
        );
      } finally {
        await pair.close();
      }
    },
  );

  test(
    'reviewed choices reject intervening edits without losing the held candidate',
    () async {
      final pair = await _Pair.create();
      try {
        final ref = FieldRef(pair.initial.id, pair.initial.fields.single.id);
        await pair.a.service.owner.correctValue(ref, 'SYNTHETIC_A');
        await pair.b.service.owner.correctValue(ref, 'SYNTHETIC_B');
        await pair.a.receive((await pair.b.after(0)).single.batch);
        final old = (await pair.a.incremental.conflicts()).single;
        await pair.a.service.owner.correctValue(ref, 'SYNTHETIC_NEWER_A');
        await expectLater(
          pair.a.incremental.resolveConflict(
            cursor: old['cursor'] as int,
            token: old['token'] as String,
            useIncoming: true,
            operationId: 'stale-choice',
          ),
          throwsA(
            isA<StorageFailure>().having(
              (e) => e.code,
              'code',
              'sync_conflict_changed',
            ),
          ),
        );
        expect(
          pair.a.repo.items.single.fields.single.value,
          'SYNTHETIC_NEWER_A',
        );
        final fresh = (await pair.a.incremental.conflicts()).single;
        await pair.a.incremental.resolveConflict(
          cursor: fresh['cursor'] as int,
          token: fresh['token'] as String,
          useIncoming: false,
          operationId: 'fresh-choice',
        );
        expect((await pair.a.incremental.status()).conflicts, 0);
      } finally {
        await pair.close();
      }
    },
  );

  test(
    'credential choices never expose values in previews and retain both protected materials',
    () async {
      final pair = await _Pair.create();
      try {
        final c = await pair.a.service.owner.createStringCredential(
          name: '合成密码',
          publicPurpose: '合成用途',
          secret: 'SYNTHETIC_CREDENTIAL_BASE',
        );
        final base = (await pair.a.after(0)).single;
        expect((await pair.b.receive(base.batch)).conflict, false);
        await pair.a.service.owner.rotateStringCredential(
          c.id,
          c.revision,
          'SYNTHETIC_CREDENTIAL_A',
        );
        await pair.b.service.owner.rotateStringCredential(
          c.id,
          c.revision,
          'SYNTHETIC_CREDENTIAL_B',
        );
        final a = (await pair.a.after(base.cursor)).single;
        final b = (await pair.b.after(1)).single;
        expect((await pair.a.receive(b.batch)).conflict, true);
        expect((await pair.b.receive(a.batch)).conflict, true);
        final review = (await pair.a.incremental.conflicts()).single;
        expect(jsonEncode(review), isNot(contains('SYNTHETIC_CREDENTIAL')));
        expect(
          jsonEncode(review),
          isNot(contains(base64Encode(utf8.encode('SYNTHETIC_CREDENTIAL_A')))),
        );
        await pair.a.incremental.resolveConflict(
          cursor: review['cursor'] as int,
          token: review['token'] as String,
          useIncoming: true,
          operationId: 'choose-credential',
        );
        final result = (await pair.a.after(a.cursor)).single.batch;
        expect((await pair.b.receive(result)).conflict, false);
        for (final device in [pair.a, pair.b]) {
          expect(device.repo.managedCredentials.single.version, 3);
          expect(
            utf8.decode(
              device.repo.credentialMaterials
                  .singleWhere((m) => m.version == 3)
                  .bytes,
            ),
            'SYNTHETIC_CREDENTIAL_B',
          );
          final db = device.inspect();
          try {
            final archives = db
                .select('SELECT payload FROM credential_material_snapshots')
                .map((r) => r['payload'] as String)
                .join();
            expect(
              archives,
              contains(base64Encode(utf8.encode('SYNTHETIC_CREDENTIAL_A'))),
            );
            expect(
              archives,
              contains(base64Encode(utf8.encode('SYNTHETIC_CREDENTIAL_B'))),
            );
          } finally {
            db.close();
          }
          final snapshot = await LibraryReplication(
            device.repo,
          ).snapshotContents();
          snapshot.validate(DateTime.now().toUtc());
        }
      } finally {
        await pair.close();
      }
    },
  );
  test(
    'deleted directory dependency is held and reviewed with its information while unrelated changes continue',
    () async {
      final pair = await _Pair.create();
      try {
        final dir = await pair.a.service.owner.createDirectory('合成目录');
        final base = (await pair.a.after(0)).single;
        expect((await pair.b.receive(base.batch)).conflict, false);
        await pair.a.service.owner.deleteDirectory(dir.id, dir.version);
        final deletion = (await pair.a.after(base.cursor)).single;
        await pair.b.service.owner.organizeInformation(
          pair.initial.id,
          directoryId: dir.id,
          expectedVersion: 1,
        );
        final b = (await pair.b.after(1)).single;
        expect(
          b.batch.dependencies.keys,
          contains(LibrarySyncKey(LibrarySyncKind.directory, dir.id)),
        );
        expect((await pair.a.receive(b.batch)).conflict, true);
        await pair.b.service.owner.createInformation('不相关资料', '', [
          const FieldInput('正文', '', 'INDEPENDENT'),
        ]);
        final independent = (await pair.b.after(b.cursor)).single;
        expect((await pair.a.receive(independent.batch)).conflict, false);
        final review = (await pair.a.incremental.conflicts()).single;
        expect(review['items'] as List, hasLength(2));
        await pair.a.incremental.resolveConflict(
          cursor: review['cursor'] as int,
          token: review['token'] as String,
          useIncoming: true,
          operationId: 'restore-dependency',
        );
        final resolved = (await pair.a.after(
          deletion.cursor,
        )).where((e) => e.batch.operationId == 'restore-dependency').single;
        expect((await pair.b.receive(resolved.batch)).conflict, false);
        expect(
          pair.a.repo.items
              .singleWhere((i) => i.id == pair.initial.id)
              .directoryId,
          dir.id,
        );
        expect(pair.a.repo.directories.single.id, dir.id);
        expect((await pair.a.incremental.status()).conflicts, 0);
      } finally {
        await pair.close();
      }
    },
  );

  test(
    'purging an attachment whose digest is already cached in library_sync_blobs syncs cleanly',
    () async {
      var now = DateTime.utc(2026, 12, 1);
      final pair = await _Pair.create(clock: () => now);
      try {
        final input = File('${pair.root.path}/dup.bin');
        final bytes = [9, 8, 7, 6, 5];
        await input.writeAsBytes(bytes);
        final draft = await pair.a.service.owner.beginInformationFileDraft();
        late final InformationItem item;
        try {
          final staged = await pair.a.service.owner.stageInformationFile(
            draft,
            input.path,
          );
          item = await pair.a.service.owner.commitInformationDraft(
            draft,
            'file-purge-blob-dup',
            InformationDraftInput(
              name: '重复摘要附件',
              description: '',
              fields: [InformationDraftField.stagedFile('文件', '', staged.id)],
            ),
          );
        } finally {
          await pair.a.service.owner.releaseInformationFileDraft(draft);
        }
        var cursor = 0;
        for (final entry in await pair.a.after(cursor)) {
          expect((await transfer(pair.a, pair.b, entry.batch)).conflict, false);
          cursor = entry.cursor;
        }
        final ref = item.fields.single.attachment!;
        final versions = await pair.a.repo.informationAttachmentVersions(
          ref.attachmentId,
        );
        await pair.b.incremental.cacheAttachment(
          versions.single,
          Stream.value(bytes),
        );
        await pair.a.service.owner.deleteInformation(item.id, item.version);
        now = now.add(const Duration(days: 31));
        await pair.a.service.owner.purgeInformationAttachments();
        final afterEntries = await pair.a.after(cursor);
        expect(afterEntries, isNotEmpty);
        for (final entry in afterEntries) {
          expect((await transfer(pair.a, pair.b, entry.batch)).conflict, false);
        }
        final db = pair.b.inspect();
        try {
          final rows = db.select(
            'SELECT body FROM information_attachment_versions WHERE attachment_id=? AND version=?',
            [ref.attachmentId, ref.attachmentVersion],
          );
          expect(rows.single['body'], isNull);
          final triggers = db.select(
            "SELECT name, sql FROM sqlite_master WHERE type='trigger' AND name LIKE 'sync_retain_attachment_%'",
          );
          expect(triggers, hasLength(2));
          for (final row in triggers) {
            expect(
              row['sql'],
              contains('NOT EXISTS(SELECT 1 FROM library_sync_blobs'),
            );
          }
        } finally {
          db.close();
        }
      } finally {
        await pair.close();
      }
    },
  );
}
