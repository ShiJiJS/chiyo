part of 'info_storage.dart';

final class LibraryIncrementalEntry {
  LibraryIncrementalEntry._(this.cursor, this.batch);
  final int cursor;
  final LibrarySyncBatch batch;
}

/// Trusted owner-only durable delta projection. The caller holds Owner's
/// snapshot/write barrier, including while project() catches up local edits.
/// Unchanged polls only inspect cursors; they do not snapshot or rewrite data.
final class LibraryIncremental {
  LibraryIncremental(this.replication);
  final LibraryReplication replication;
  EncryptedInformationRepository get _repo => replication.repository;
  _InformationDatabase get _db => _repo._db;

  Future<void> start({
    LibraryReplicaContents? initialContents,
    LibrarySyncBaseline? baseline,
  }) async {
    final identity = await replication.identity();
    await LibraryChangeJournal(replication).start();
    await _db.transaction(() async {
      await _db.customStatement(
        'CREATE TABLE IF NOT EXISTS library_sync_projection('
        'singleton INTEGER PRIMARY KEY CHECK(singleton=1),'
        'library_id TEXT NOT NULL,replica_id TEXT NOT NULL,'
        'raw_cursor INTEGER NOT NULL,local_sequence INTEGER NOT NULL,initial_baseline_digest TEXT)',
      );
      await _db.customStatement(
        'CREATE TABLE IF NOT EXISTS library_sync_units('
        'kind TEXT NOT NULL,id TEXT NOT NULL,version TEXT NOT NULL,'
        'content TEXT,PRIMARY KEY(kind,id))',
      );
      await _db.customStatement(
        'CREATE TABLE IF NOT EXISTS library_sync_feed('
        'cursor INTEGER PRIMARY KEY AUTOINCREMENT,source_id TEXT NOT NULL,'
        'operation_id TEXT NOT NULL,sequence INTEGER NOT NULL,digest TEXT NOT NULL,'
        "payload TEXT NOT NULL,outcome TEXT NOT NULL CHECK(outcome IN ('applied','conflict')),"
        'local_candidate TEXT,UNIQUE(source_id,operation_id),UNIQUE(source_id,sequence))',
      );
      await _db.customStatement(
        'CREATE TABLE IF NOT EXISTS library_sync_progress('
        'peer_id TEXT PRIMARY KEY,cursor INTEGER NOT NULL CHECK(cursor>=0),'
        'uploaded_cursor INTEGER NOT NULL DEFAULT 0 CHECK(uploaded_cursor>=0))',
      );
      // Development format 58 had only a pull cursor. Preserve it while adding
      // an independent acknowledgement of our own feed at this physical peer.
      final progressColumns = await _db
          .customSelect('PRAGMA table_info(library_sync_progress)')
          .get();
      if (!progressColumns.any(
        (row) => row.read<String>('name') == 'uploaded_cursor',
      )) {
        await _db.customStatement(
          'ALTER TABLE library_sync_progress ADD COLUMN uploaded_cursor INTEGER NOT NULL DEFAULT 0 CHECK(uploaded_cursor>=0)',
        );
      }
      await _db.customStatement(
        'CREATE TABLE IF NOT EXISTS library_sync_blobs('
        'digest TEXT PRIMARY KEY,byte_length INTEGER NOT NULL,body BLOB NOT NULL '
        'CHECK(length(body)=byte_length))',
      );
      await _db.customStatement(
        'CREATE TABLE IF NOT EXISTS library_sync_resolutions('
        'conflict_cursor INTEGER PRIMARY KEY,resolution_source TEXT NOT NULL,'
        'resolution_operation TEXT NOT NULL)',
      );
      await _db.customStatement(
        'CREATE TABLE IF NOT EXISTS library_sync_parent_versions('
        'kind TEXT NOT NULL,id TEXT NOT NULL,version TEXT NOT NULL,parent TEXT NOT NULL,'
        'PRIMARY KEY(kind,id,version,parent))',
      );
      await _db.customStatement(
        'CREATE TABLE IF NOT EXISTS library_sync_resolution_commands('
        'operation_id TEXT PRIMARY KEY,cursor INTEGER NOT NULL,token TEXT NOT NULL,use_incoming INTEGER NOT NULL)',
      );
      await _repo._requireAdmissionFormat(_libraryDirectionalSyncFormat);
      final previous = await _db
          .customSelect(
            'SELECT library_id,replica_id,initial_baseline_digest FROM library_sync_projection',
          )
          .get();
      if (previous.isNotEmpty) {
        if (previous.single.read<String>('library_id') != identity.libraryId ||
            previous.single.read<String>('replica_id') != identity.replicaId) {
          throw const StorageFailure('sync_base_changed');
        }
        if (baseline != null &&
            previous.single.readNullable<String>('initial_baseline_digest') !=
                baseline.digest) {
          throw const StorageFailure('sync_operation_conflict');
        }
        await _ensureAttachmentRetentionTriggers();
        return;
      }
      final contents = initialContents ?? await replication.snapshotContents();
      if (contents.libraryId != identity.libraryId)
        throw const StorageFailure('sync_base_changed');
      contents.validate(_repo._clock().toUtc());
      if (baseline != null &&
          (baseline.libraryId != identity.libraryId ||
              baseline.sourceReplicaId == identity.replicaId ||
              !_sameKeys(
                contents.units.keys.toSet(),
                baseline.versions.keys.toSet().difference(baseline.tombstones),
              ))) {
        throw const StorageFailure('sync_base_changed');
      }
      for (final entry in contents.units.entries) {
        final version =
            baseline?.versions[entry.key] ??
            crypto.sha256
                .convert(
                  utf8.encode(
                    _syncJson({
                      'libraryId': identity.libraryId,
                      'key': entry.key.toJson(),
                      'content': entry.value,
                    }),
                  ),
                )
                .toString();
        await _saveUnit(entry.key, version, entry.value);
      }
      if (baseline != null) {
        for (final key in baseline.tombstones) {
          await _saveUnit(key, baseline.versions[key]!, null);
        }
        await _db.customStatement(
          'INSERT INTO library_sync_progress(peer_id,cursor) VALUES(?,?)',
          [baseline.sourceReplicaId, baseline.cursor],
        );
      }
      final cursor = await _rawCursor();
      await _db.customStatement(
        'INSERT INTO library_sync_projection(singleton,library_id,replica_id,raw_cursor,local_sequence,initial_baseline_digest) VALUES(1,?,?,?,0,?)',
        [identity.libraryId, identity.replicaId, cursor, baseline?.digest],
      );
      // Keep an original only when it is about to disappear from ordinary
      // immutable storage. This is encrypted disk staging, not an RAM prefetch.
      await _ensureAttachmentRetentionTriggers();
    });
  }

  Future<void> _ensureAttachmentRetentionTriggers() async {
    for (final operation in ['UPDATE OF body', 'DELETE']) {
      final suffix = operation.startsWith('UPDATE') ? 'purge' : 'delete';
      final triggerName = 'sync_retain_attachment_$suffix';
      final condition = operation.startsWith('UPDATE')
          ? 'AND NEW.body IS NULL '
          : '';
      final whenClause =
          'OLD.body IS NOT NULL $condition'
          'AND EXISTS(SELECT 1 FROM library_sync_projection WHERE singleton=1) '
          "AND NOT EXISTS(SELECT 1 FROM library_sync_blobs WHERE digest=json_extract(OLD.metadata,'\$.sha256'))";
      final createSql =
          'CREATE TRIGGER IF NOT EXISTS $triggerName BEFORE $operation ON information_attachment_versions '
          'WHEN $whenClause '
          "BEGIN INSERT OR IGNORE INTO library_sync_blobs(digest,byte_length,body) VALUES(json_extract(OLD.metadata,'\$.sha256'),OLD.byte_length,OLD.body); END";
      final existing = await _db
          .customSelect(
            "SELECT sql FROM sqlite_master WHERE type='trigger' AND name='$triggerName'",
          )
          .get();
      final existingSql = existing.isEmpty
          ? null
          : existing.single.readNullable<String>('sql');
      if (existingSql != null &&
          existingSql.contains('NOT EXISTS(SELECT 1 FROM library_sync_blobs')) {
        continue;
      }
      if (existingSql != null) {
        await _db.customStatement('DROP TRIGGER IF EXISTS $triggerName');
      }
      await _db.customStatement(createSql);
    }
  }

  Future<int> _rawCursor() async =>
      (await _db
              .customSelect(
                'SELECT coalesce(max(sequence),0) AS n FROM library_sync_changes',
              )
              .getSingle())
          .read<int>('n');

  /// Call alongside the initial export under the same Owner snapshot barrier,
  /// and bind the response to that export's immutable snapshot ID.
  Future<LibrarySyncBaseline> baseline(String snapshotId) async {
    replicaDigest(snapshotId);
    await project();
    final state = await _state();
    final units = await _units();
    final cursor =
        (await _db
                .customSelect(
                  'SELECT coalesce(max(cursor),0) AS n FROM library_sync_feed',
                )
                .getSingle())
            .read<int>('n');
    return LibrarySyncBaseline(
      libraryId: state.read<String>('library_id'),
      sourceReplicaId: state.read<String>('replica_id'),
      snapshotId: snapshotId,
      cursor: cursor,
      versions: {for (final entry in units.entries) entry.key: entry.value.$1},
      tombstones: {
        for (final entry in units.entries)
          if (entry.value.$2 == null) entry.key,
      },
    );
  }

  Future<int> progress(String peerReplicaId, {bool outgoing = false}) async {
    libraryReplicaId(peerReplicaId);
    await _state();
    final rows = await _db
        .customSelect(
          'SELECT ${outgoing ? 'uploaded_cursor' : 'cursor'} AS n FROM library_sync_progress WHERE peer_id=?',
          variables: [Variable(peerReplicaId)],
        )
        .get();
    return rows.isEmpty ? 0 : rows.single.read<int>('n');
  }

  Future<({LibraryReplicaIdentity identity, int cursor, int conflicts})>
  status() async {
    await project();
    final state = await _state();
    final counts = await _db
        .customSelect(
          "SELECT coalesce(max(cursor),0) AS cursor,coalesce(sum(CASE WHEN outcome='conflict' AND NOT EXISTS(SELECT 1 FROM library_sync_resolutions r WHERE r.conflict_cursor=library_sync_feed.cursor) THEN 1 ELSE 0 END),0) AS conflicts FROM library_sync_feed",
        )
        .getSingle();
    return (
      identity: LibraryReplicaIdentity(
        libraryId: state.read<String>('library_id'),
        replicaId: state.read<String>('replica_id'),
      ),
      cursor: counts.read<int>('cursor'),
      conflicts: counts.read<int>('conflicts'),
    );
  }

  Future<void> advanceProgress(
    String peerReplicaId, {
    required int expected,
    required int next,
    bool outgoing = false,
  }) async {
    libraryReplicaId(peerReplicaId);
    if (expected < 0 || next < expected || next > 9007199254740991)
      throw ArgumentError('Invalid synchronization progress');
    await _db.transaction(() async {
      final current = await progress(peerReplicaId, outgoing: outgoing);
      if (current == next) return;
      if (current != expected)
        throw const StorageFailure('sync_progress_changed');
      final column = outgoing ? 'uploaded_cursor' : 'cursor';
      await _db.customStatement(
        'INSERT INTO library_sync_progress(peer_id,cursor,uploaded_cursor) VALUES(?,?,?) '
        'ON CONFLICT(peer_id) DO UPDATE SET $column=excluded.$column',
        [peerReplicaId, outgoing ? 0 : next, outgoing ? next : 0],
      );
    });
  }

  Future<QueryRow> _state() async {
    if (_repo._closed) throw const StorageFailure('library_closed');
    final identity = await replication.identity();
    final rows = await _db
        .customSelect('SELECT * FROM library_sync_projection WHERE singleton=1')
        .get();
    if (rows.length != 1 ||
        rows.single.read<String>('library_id') != identity.libraryId ||
        rows.single.read<String>('replica_id') != identity.replicaId)
      throw const StorageFailure('sync_base_changed');
    return rows.single;
  }

  Future<Map<LibrarySyncKey, (String, Map<String, Object?>?)>>
  _units() async => {
    for (final row
        in await _db
            .customSelect(
              'SELECT kind,id,version,content FROM library_sync_units ORDER BY kind,id',
            )
            .get())
      LibrarySyncKey(
        LibrarySyncKind.values.byName(row.read<String>('kind')),
        row.read<String>('id'),
      ): (
        row.read<String>('version'),
        row.readNullable<String>('content') == null
            ? null
            : decodeProtocolObject(
                row.read<String>('content'),
                maxBytes: LibrarySyncBatch.maxBytes,
              ),
      ),
  };

  Future<void> _saveUnit(
    LibrarySyncKey key,
    String version,
    Map<String, Object?>? content,
  ) => _db.customStatement(
    'INSERT INTO library_sync_units(kind,id,version,content) VALUES(?,?,?,?) '
    'ON CONFLICT(kind,id) DO UPDATE SET version=excluded.version,content=excluded.content',
    [
      key.kind.name,
      key.id,
      version,
      content == null ? null : _syncJson(content),
    ],
  );

  /// Persist pending local changes before exporting or comparing a peer batch.
  Future<void> project() async {
    final state = await _state();
    final cursor = state.read<int>('raw_cursor');
    if (await _rawCursor() == cursor) return;
    await _db.transaction(() async {
      final start = await _state();
      var units = await _units();
      var contents =
          LibraryReplicaContents._(start.read<String>('library_id'), {
            for (final entry in units.entries)
              if (entry.value.$2 != null) entry.key: entry.value.$2!,
          });
      var sequence = start.read<int>('local_sequence');
      final pending = <LibrarySqlChangeGroup>[];
      var scanCursor = start.read<int>('raw_cursor');
      while (true) {
        final groups = await LibraryChangeJournal(
          replication,
        ).after(scanCursor, limit: 256);
        if (groups.isEmpty) break;
        for (final group in groups) {
          scanCursor = group.sequence;
          pending.add(group);
          LibraryReplicaContents next;
          try {
            next = contents.replaying(pending, _repo._clock().toUtc());
          } on StorageFailure catch (error) {
            // Ordered audit writes can temporarily reference a not-yet-persisted
            // fact. Keep that source group intact until its matching write exists.
            if (error.code != 'invalid_backup') rethrow;
            continue;
          }
          final keys = {...contents.units.keys, ...next.units.keys};
          final edits = [
            for (final key in keys)
              if (_syncJson(contents.units[key]) != _syncJson(next.units[key]))
                LibrarySyncEdit(
                  key: key,
                  baseVersion: units[key]?.$1,
                  content: next.units[key],
                ),
          ];
          if (edits.isNotEmpty) {
            final operation = pending.length == 1
                ? group.operationId
                : crypto.sha256
                      .convert(
                        utf8.encode(
                          jsonEncode(
                            pending.map((g) => g.operationId).toList(),
                          ),
                        ),
                      )
                      .toString();
            final batch = LibrarySyncBatch(
              libraryId: start.read<String>('library_id'),
              sourceReplicaId: start.read<String>('replica_id'),
              operationId: operation,
              sequence: ++sequence,
              edits: edits,
              dependencies: _dependenciesFor(edits, next),
              dependencyVersions: {
                for (final key in _dependenciesFor(edits, next).keys)
                  key: units[key]!.$1,
              },
            );
            await _rememberParents(batch);
            for (final change in batch.changes) {
              await _saveUnit(change.key, change.version, change.content);
              units[change.key] = (change.version, change.content);
            }
            await _db.customStatement(
              "INSERT INTO library_sync_feed(source_id,operation_id,sequence,digest,payload,outcome) VALUES(?,?,?,?,?,'applied')",
              [
                batch.sourceReplicaId,
                batch.operationId,
                batch.sequence,
                batch.digest,
                jsonEncode(batch.toJson()),
              ],
            );
          }
          await _db.customStatement(
            'UPDATE library_sync_projection SET raw_cursor=?,local_sequence=? WHERE singleton=1',
            [group.sequence, sequence],
          );
          contents = next;
          pending.clear();
        }
      }
      if (pending.isNotEmpty) {
        throw const StorageFailure('sync_projection_incomplete');
      }
    });
  }

  Future<List<LibraryIncrementalEntry>> after(
    int cursor, {
    int limit = 32,
    int byteBudget = 8 * 1024 * 1024,
  }) async {
    if (cursor < 0 ||
        limit < 1 ||
        limit > 256 ||
        byteBudget < 262144 ||
        byteBudget > LibrarySyncBatch.maxBytes) {
      throw ArgumentError('Invalid synchronization cursor');
    }
    await project();
    final metadata = await _db
        .customSelect(
          "SELECT cursor,length(CAST(payload AS BLOB)) AS bytes FROM library_sync_feed WHERE cursor>? AND outcome='applied' ORDER BY cursor LIMIT ?",
          variables: [Variable(cursor), Variable(limit)],
        )
        .get();
    final result = <LibraryIncrementalEntry>[];
    var bytes = 0;
    for (final record in metadata) {
      final length = record.read<int>('bytes');
      if (length > LibrarySyncBatch.maxBytes) {
        throw const StorageFailure('sync_batch_capacity');
      }
      // A legal large transaction is returned alone, not split into partially
      // visible records. Ordinary pages obey the smaller requested budget.
      if (result.isNotEmpty && bytes + length > byteBudget) break;
      final row = await _db
          .customSelect(
            'SELECT payload FROM library_sync_feed WHERE cursor=?',
            variables: [Variable(record.read<int>('cursor'))],
          )
          .getSingle();
      result.add(
        LibraryIncrementalEntry._(
          record.read<int>('cursor'),
          LibrarySyncBatch.decode(row.read<String>('payload')),
        ),
      );
      bytes += length;
    }
    return result;
  }
}

bool _sameKeys(Set<LibrarySyncKey> a, Set<LibrarySyncKey> b) =>
    a.length == b.length && a.containsAll(b);
