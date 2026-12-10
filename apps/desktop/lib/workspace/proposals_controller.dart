import 'dart:async';
import 'workspace_refresh.dart';
import 'package:flutter/foundation.dart';
import 'workspace_source.dart';
import 'proposal_passwords.dart';
import 'proposal_reading_state.dart';

class ProposalDraft {
  ProposalDraft(WorkspaceProposalDetail d)
    : version = d.summary.version,
      sourceFingerprint = d.snapshotDigest,
      originals = Map<String, WorkspaceProposalItem>.unmodifiable({
        for (final i in d.items) i.id: i.withoutOwnerBefore(),
      }),
      reviewToken = d.reviewToken,
      items = {
        for (final i in d.items) i.id: WorkspaceProposalItemReview.fromItem(i),
      };
  final int version;
  final String sourceFingerprint;
  final Map<String, WorkspaceProposalItem> originals;
  String reviewToken;
  final Map<String, WorkspaceProposalItemReview> items;
  bool dirty = false;
}

/// Owns transient Owner review, not a second set of proposal/record facts.
/// Navigation keeps the controller alive; terminal source rows clear bodies.
class ProposalsController extends ChangeNotifier {
  ProposalsController(this.source, this.changes) {
    _subscription = changes.listen((ref) {
      if (_closed) return;
      _invalidateOwnerBefore(ref);
      if (frozen) return;
      unawaited(load(background: true));
    });
  }
  final WorkspaceProposalSource source;

  WorkspaceProposalChange _reviewedCommand(
    WorkspaceProposalAction action, {
    String? operationId,
  }) {
    final d = detail!;
    return WorkspaceProposalChange(
      operationId: operationId ?? workspaceOperationId(),
      proposalId: d.summary.id,
      version: d.summary.version,
      reviewToken: action == WorkspaceProposalAction.confirm
          ? draft!.reviewToken
          : d.reviewToken,
      action: action,
      reviewed: action == WorkspaceProposalAction.reject
          ? []
          : [for (final i in d.items) draft!.items[i.id]!],
    );
  }

  final Stream<WorkspaceRecordRef?> changes;
  late final StreamSubscription<WorkspaceRecordRef?> _subscription;
  WorkspaceProposalResults? results;
  WorkspaceProposalDetail? detail;
  WorkspaceCatalog? catalog;
  WorkspaceFailure? readFailure, writeFailure;
  WorkspaceProposalFilter filter = WorkspaceProposalFilter.pending;
  WorkspaceProposalKind? kind;
  String keyword = '';
  int offset = 0, limit = 20, viewRevision = 0, _generation = 0;
  String? selection, notice;
  String? lastHandledId, lastHandledTitle;
  bool loading = false, reading = false, busy = false, _closed = false;
  double listScroll = 0;
  final _positions = <String, double>{};
  final _activeItems = <String, String>{};
  final _readingStates = <(String?, String), ProposalReadingState>{};
  ProposalReadingState readingState(String itemId) =>
      _readingStates.putIfAbsent((selection, itemId), ProposalReadingState.new);
  String? get activeItemId {
    final items = reviewItems;
    final current = _activeItems[selection];
    return items.any((i) => i.id == current) ? current : items.firstOrNull?.id;
  }

  void selectItem(String id) {
    if (frozen || !reviewItems.any((i) => i.id == id) || selection == null) {
      return;
    }
    _activeItems[selection!] = id;
    _notify();
  }

  final _drafts = <String, ProposalDraft>{};
  WorkspaceProposalChange? _command;
  WorkspaceProposalDetail? _passwordFillBefore;
  ProposalDraft? get draft =>
      detail == null ? _drafts[selection] : _drafts[detail!.summary.id];
  String get _positionKey => '$selection/$activeItemId';
  double get detailScroll => _positions[_positionKey] ?? 0;
  set detailScroll(double value) {
    if (selection != null) _positions[_positionKey] = value;
  }

  bool get uncertain => writeFailure?.code == 'unknown_outcome';
  bool get frozen => busy || uncertain;
  bool get needsNewReview =>
      detail != null &&
      draft != null &&
      draft!.sourceFingerprint != detail!.snapshotDigest;
  List<WorkspaceProposalItem> get reviewItems => needsNewReview
      ? List.unmodifiable(draft!.originals.values)
      : detail?.items ?? const [];
  bool get needsReview =>
      detail != null &&
      draft != null &&
      (draft!.version != detail!.summary.version ||
          draft!.reviewToken != detail!.reviewToken ||
          needsNewReview);
  bool get _readable =>
      !_closed &&
      !frozen &&
      !loading &&
      !reading &&
      readFailure == null &&
      detail != null &&
      selection == detail!.summary.id;

  bool isPasswordMissing(WorkspaceProposalItem item) {
    final summary = detail?.summary;
    return summary != null &&
        item.credential?.ready == false &&
        passwords?.ready(summary.id, summary.version, item.id) != true;
  }

  bool get canConfirm =>
      _readable &&
      detail!.canConfirm &&
      draft != null &&
      !needsReview &&
      detail!.items.isNotEmpty &&
      !detail!.items.any(isPasswordMissing) &&
      writeFailure?.code != 'conflict';
  bool get canReject => _readable && detail!.summary.pending;
  bool get canEdit =>
      _readable &&
      detail!.summary.pending &&
      detail!.summary.kind != WorkspaceProposalKind.deletion &&
      detail!.summary.kind != WorkspaceProposalKind.organization &&
      draft != null &&
      !needsNewReview;
  void _notify() {
    if (!_closed) notifyListeners();
  }

  void _invalidateOwnerBefore(WorkspaceRecordRef? ref) {
    final d = detail;
    if (d == null ||
        !d.items.any(
          (i) =>
              i.before != null && (ref == null || i.before!.record.ref == ref),
        )) {
      return;
    }
    detail = WorkspaceProposalDetail(
      summary: d.summary,
      reviewToken: d.reviewToken,
      items: d.items.map(
        (i) => i.before != null && (ref == null || i.before!.record.ref == ref)
            ? i.withoutOwnerBefore()
            : i,
      ),
      targets: d.targets,
      notice: d.notice,
      currentTargetRef: d.currentTargetRef,
      currentAvailable: d.currentAvailable,
      organization: d.organization,
    );
    _notify();
  }

  WorkspaceProposalQuery _query({int? at}) => WorkspaceProposalQuery(
    keyword: keyword,
    filter: filter,
    kind: kind,
    offset: at ?? offset,
    limit: limit,
  );

  final _refresh = WorkspaceRefresh();
  bool backgroundLoading = false;
  Future<void> load({bool background = false}) =>
      _refresh.run(() => _load(background: background), background: background);

  Future<void> _load({required bool background}) async {
    if (_closed || frozen) return;
    final generation = ++_generation;
    backgroundLoading = background;
    loading = !background || results == null;
    if (!background) readFailure = null;
    if (loading) _notify();
    try {
      var found = await source.query(_query(), keepSelection: selection);
      if (_closed || generation != _generation) return;
      if (filter == WorkspaceProposalFilter.pending &&
          selection != null &&
          found.selection != selection &&
          detail != null) {
        WorkspaceProposalDetail? old;
        try {
          old = await source.read(selection!);
        } on WorkspaceFailure catch (e) {
          if (e.code != 'not_found') rethrow;
          _drafts.remove(selection);
          _positions.remove(selection);
        }
        if (_closed || generation != _generation) return;
        if (old != null && !old.summary.pending) {
          filter = WorkspaceProposalFilter.all;
          notice = '所选提案已处理，正在显示它的结果。';
          found = await source.query(_query(), keepSelection: selection);
          if (_closed || generation != _generation) return;
        }
      }
      if (found.selectionIndex case final index?
          when index < found.offset || index >= found.offset + limit) {
        found = await source.query(
          _query(at: index ~/ limit * limit),
          keepSelection: found.selection,
        );
        if (_closed || generation != _generation) return;
      }
      results = found;
      offset = found.offset;
      if (selection != found.selection) {
        notice = null;
        lastHandledId = null;
        lastHandledTitle = null;
        writeFailure = null;
      }
      selection = found.selection;
      if (selection == null) {
        detail = null;
        readFailure = null;
        return;
      }
      reading = !background || detail == null;
      if (reading) _notify();
      final current = await source.read(selection!);
      final currentCatalog = (!background || catalog == null)
          ? await source.catalog()
          : catalog!;
      if (_closed || generation != _generation) return;
      readFailure = null;
      detail = current;
      catalog = currentCatalog;
      if (!current.summary.pending) {
        _drafts.remove(current.summary.id);
      } else {
        _drafts.putIfAbsent(current.summary.id, () => ProposalDraft(current));
      }
    } catch (error) {
      if (!_closed && generation == _generation) {
        readFailure = error is WorkspaceFailure
            ? error
            : const WorkspaceFailure('unavailable', '暂时无法读取提案，请重试。');
      }
    } finally {
      if (!_closed && generation == _generation) {
        loading = reading = backgroundLoading = false;
        _notify();
      }
    }
  }

  Future<void> open(String id) async {
    if (frozen || _closed) return;
    selection = id;
    detail = null;
    keyword = '';
    filter = WorkspaceProposalFilter.all;
    kind = null;
    offset = 0;
    listScroll = 0;
    viewRevision++;
    notice = null;
    lastHandledId = null;
    lastHandledTitle = null;
    writeFailure = null;
    await load();
  }

  Future<void> openLastHandled() async {
    final id = lastHandledId;
    if (id == null || frozen || _closed) return;
    await open(id);
  }

  Future<void> select(String id) async {
    if (frozen || _closed) return;
    selection = id;
    notice = null;
    lastHandledId = null;
    lastHandledTitle = null;
    writeFailure = null;
    readFailure = null;
    final inPage =
        results != null &&
        results!.items.any((x) => x.id == id) &&
        catalog != null;
    if (!inPage) {
      await load();
      return;
    }
    final generation = ++_generation;
    loading = false;
    backgroundLoading = false;
    reading = true;
    _notify();
    try {
      final current = await source.read(id);
      if (_closed || generation != _generation) return;
      detail = current;
      if (!current.summary.pending) {
        _drafts.remove(current.summary.id);
      } else {
        _drafts.putIfAbsent(current.summary.id, () => ProposalDraft(current));
      }
    } catch (error) {
      if (!_closed && generation == _generation) {
        readFailure = error is WorkspaceFailure
            ? error
            : const WorkspaceFailure('unavailable', '暂时无法读取提案，请重试。');
      }
    } finally {
      if (!_closed && generation == _generation) {
        reading = false;
        _notify();
      }
    }
  }

  ProposalPasswords? _passwords;
  ProposalPasswords? get passwords => _passwords;
  void bindPasswords(ProposalPasswords? value) {
    if (identical(value, _passwords)) return;
    _passwords?.removeListener(_notify);
    _passwords = value;
    value?.addListener(_notify);
  }

  /// A private fill must never silently adopt an intervening Agent revision.
  Future<void> _reloadFilledPasswords(
    WorkspaceProposalDetail previous,
    Set<String> filled,
  ) async {
    final old = draft!;
    final current = await source.read(previous.summary.id);
    if (current.summary.version != previous.summary.version + 1 ||
        old.version != previous.summary.version ||
        current.items.length != previous.items.length ||
        current.snapshotDigestAtVersion(current.summary.version) !=
            previous.snapshotDigestAtVersion(current.summary.version)) {
      throw const WorkspaceFailure('conflict', '提案内容已变化，密码输入仍保留，请重新核对。');
    }
    for (final id in filled) {
      final before = previous.items.where((i) => i.id == id).firstOrNull;
      final after = current.items.where((i) => i.id == id).firstOrNull;
      if (before?.credential?.source != 'owner' ||
          after?.credential?.source != 'owner' ||
          after?.credential?.ready != true) {
        throw const WorkspaceFailure('conflict', '密码填写状态已变化，请重新核对。');
      }
    }
    final next = ProposalDraft(current)
      ..items.addAll(old.items)
      ..dirty = old.dirty;
    detail = current;
    _drafts[current.summary.id] = next;
  }

  Future<void> _changeQuery(VoidCallback change) async {
    if (frozen || _closed) return;
    change();
    selection = null;
    detail = null;
    offset = 0;
    listScroll = 0;
    viewRevision++;
    notice = null;
    lastHandledId = null;
    lastHandledTitle = null;
    writeFailure = null;
    await load();
  }

  Future<void> search(String text) => _changeQuery(() => keyword = text);
  Future<void> setFilter(WorkspaceProposalFilter value) =>
      _changeQuery(() => filter = value);
  Future<void> setKind(WorkspaceProposalKind? value) =>
      _changeQuery(() => kind = value);
  Future<void> page(int value) async {
    if (frozen || _closed) return;
    offset = value;
    notice = null;
    lastHandledId = null;
    lastHandledTitle = null;
    selection = null;
    detail = null;
    listScroll = 0;
    viewRevision++;
    writeFailure = null;
    await load();
  }

  bool editItem(
    String proposalId,
    int version,
    WorkspaceProposalItemReview review,
  ) {
    if (!canEdit ||
        selection != proposalId ||
        draft!.version != version ||
        detail!.summary.version != version ||
        !draft!.items.containsKey(review.itemId)) {
      return false;
    }
    draft!.items[review.itemId] = review;
    draft!.dirty = true;
    if (writeFailure?.code != 'conflict') writeFailure = null;
    _notify();
    return true;
  }

  Future<void> reviewCurrent() async {
    if (_closed || frozen) return;
    final id = selection, old = draft;
    await load();
    if (_closed ||
        selection != id ||
        readFailure != null ||
        old == null ||
        detail == null) {
      return;
    }
    if (!detail!.summary.pending) {
      writeFailure = null;
      notice = '提案已处理，正在显示结果。';
      _notify();
      return;
    }
    // A new proposal version requires a new review, not transplantation of an
    // old body onto new item/field identities. Fixed snapshots stay unchanged.
    if (old.sourceFingerprint != detail!.snapshotDigest ||
        old.version != detail!.summary.version ||
        !setEquals(
          old.items.keys.toSet(),
          detail!.items.map((i) => i.id).toSet(),
        )) {
      writeFailure = const WorkspaceFailure(
        'conflict',
        '提案版本或资料身份已变化；原审阅保留，不能自动套用。',
      );
      _notify();
      return;
    }
    old.reviewToken = detail!.reviewToken;
    writeFailure = null;
    notice = '已读取当前提案与分类，原编辑仍保留；请核对后再决定。';
    _notify();
  }

  /// Start a fresh review only after the Owner discards the old local draft.
  Future<void> restartReview(String proposalId) async {
    if (!_readable ||
        selection != proposalId ||
        !detail!.summary.pending ||
        !needsNewReview) {
      return;
    }
    await load();
    if (!_readable || selection != proposalId || !detail!.summary.pending) {
      return;
    }
    _drafts[proposalId] = ProposalDraft(detail!);
    detailScroll = 0;
    writeFailure = null;
    notice = '已重新读取当前提案。旧审阅的编辑已放弃，请核对这份内容后再批准。';
    _notify();
  }

  WorkspaceProposalReceipt _check(WorkspaceProposalReceipt r) =>
      WorkspaceProposalExpectation(detail!).check(_command!, r);

  Future<void> _finished(WorkspaceProposalReceipt r) async {
    final handledId = r.proposalId;
    final handledTitle = detail?.summary.title;
    final stayPending = filter == WorkspaceProposalFilter.pending;
    String? nextSelection;
    if (stayPending) {
      final items = results?.items ?? const <WorkspaceProposalSummary>[];
      final oldIdx = items.indexWhere((x) => x.id == handledId);
      final remaining = items.where((x) => x.id != handledId).toList();
      if (remaining.isNotEmpty) {
        nextSelection = oldIdx >= 0 && oldIdx < remaining.length
            ? remaining[oldIdx].id
            : remaining.last.id;
      }
    } else {
      nextSelection = handledId;
    }
    final resultNotice = r.action == WorkspaceProposalAction.confirm
        ? r.awaitingItemIds.isNotEmpty
              ? '批准已记录，具体入库情况见下方。'
              : handledTitle != null && handledTitle.isNotEmpty
              ? '已保存「$handledTitle」，本次提案结果已记录。'
              : '本次提案结果已记录。'
        : handledTitle != null && handledTitle.isNotEmpty
        ? '已拒绝「$handledTitle」，信息库没有因此改变。'
        : '已拒绝提案，信息库没有因此改变。';
    final generation = ++_generation;
    _command = null;
    _passwordFillBefore = null;
    writeFailure = null;
    _drafts.remove(handledId);
    passwords?.clear(handledId);
    _positions[handledId] = 0;
    try {
      var found = await source.query(_query(), keepSelection: nextSelection);
      if (_closed || generation != _generation) return;
      if (found.selectionIndex case final index?
          when index < found.offset || index >= found.offset + limit) {
        found = await source.query(
          _query(at: index ~/ limit * limit),
          keepSelection: found.selection,
        );
        if (_closed || generation != _generation) return;
      }
      WorkspaceProposalDetail? nextDetail;
      WorkspaceCatalog? nextCatalog = catalog;
      if (found.selection != null) {
        nextDetail = await source.read(found.selection!);
        nextCatalog = await source.catalog();
        if (_closed || generation != _generation) return;
      }
      results = found;
      offset = found.offset;
      selection = found.selection;
      detail = nextDetail;
      if (nextCatalog != null) catalog = nextCatalog;
      if (nextDetail != null) {
        if (!nextDetail.summary.pending) {
          _drafts.remove(nextDetail.summary.id);
        } else {
          _drafts.putIfAbsent(
            nextDetail.summary.id,
            () => ProposalDraft(nextDetail!),
          );
        }
      }
      readFailure = null;
      lastHandledId = stayPending ? handledId : null;
      lastHandledTitle = stayPending ? handledTitle : null;
      notice = resultNotice;
      busy = false;
      _notify();
    } catch (error) {
      if (!_closed && generation == _generation) {
        detail = null;
        selection = stayPending ? nextSelection : handledId;
        lastHandledId = stayPending ? handledId : null;
        lastHandledTitle = stayPending ? handledTitle : null;
        notice = resultNotice;
        readFailure = error is WorkspaceFailure
            ? error
            : const WorkspaceFailure('unavailable', '暂时无法读取提案，请重试。');
        busy = false;
        _notify();
      }
    }
  }

  Future<void> decide(WorkspaceProposalAction action) async {
    if (action == WorkspaceProposalAction.confirm ? !canConfirm : !canReject) {
      return;
    }
    busy = true;
    writeFailure = null;
    notice = null;
    _notify();
    try {
      if (action == WorkspaceProposalAction.confirm && passwords != null) {
        final previous = detail!;
        _passwordFillBefore = previous;
        final filled = await passwords!.store(
          previous.summary.id,
          previous.summary.version,
        );
        if (filled.isNotEmpty) await _reloadFilledPasswords(previous, filled);
        _passwordFillBefore = null;
      }
      _command = _reviewedCommand(action);
      final receipt = await source.change(_command!);
      if (!_closed) await _finished(_check(receipt));
    } catch (error) {
      if (!_closed) {
        busy = false;
        writeFailure = error is WorkspaceFailure
            ? error
            : const WorkspaceFailure('unknown_outcome', '提案结果暂时无法确认，请先核对原操作。');
        if (_passwordFillBefore != null &&
            !{
              'validation',
              'conflict',
              'library_changed',
            }.contains(writeFailure!.code)) {
          writeFailure = const WorkspaceFailure(
            'unknown_outcome',
            '密码填写结果尚未确认，输入仍保留，请核对原操作。',
          );
        }
        if (!uncertain) _passwordFillBefore = null;
        if (!uncertain) _command = null;
        _notify();
      }
    }
  }

  Future<void> reconcile() async {
    if (_closed ||
        !uncertain ||
        busy ||
        (_command == null && _passwordFillBefore == null)) {
      return;
    }
    busy = true;
    _notify();
    try {
      final before = _passwordFillBefore;
      if (_command == null && before != null) {
        final filled = await passwords!.reconcile(
          before.summary.id,
          before.summary.version,
        );
        if (_closed) return;
        if (filled != null && filled.isNotEmpty) {
          await _reloadFilledPasswords(before, filled);
        }
        _passwordFillBefore = null;
        busy = false;
        writeFailure = null;
        notice = filled == null
            ? '已确认密码尚未保存，输入仍保留；请核对后重试。'
            : '密码填写已核对，资料尚未入库；请核对后保存整份提案。';
        _notify();
        return;
      }
      final r = await source.receipt(_command!.operationId);
      if (_closed) return;
      if (r != null) {
        await _finished(_check(r));
      } else {
        busy = false;
        _command = null;
        writeFailure = null;
        notice = '已确认本次尚未提交，原编辑仍保留；请核对后明确再次决定。';
        _notify();
        await load();
      }
    } catch (error) {
      if (!_closed) {
        busy = false;
        if (_passwordFillBefore != null &&
            error is WorkspaceFailure &&
            {
              'conflict',
              'library_changed',
              'validation',
            }.contains(error.code)) {
          _passwordFillBefore = null;
          writeFailure = error;
          _notify();
          return;
        }
        writeFailure = const WorkspaceFailure(
          'unknown_outcome',
          '仍无法确认本次提案结果，请稍后核对原操作。',
        );
        _notify();
      }
    }
  }

  void resetView() {
    if (frozen || _closed) return;
    _generation++;
    _drafts.clear();
    _passwordFillBefore = null;
    _positions.clear();
    selection = null;
    detail = null;
    results = null;
    readFailure = writeFailure = null;
    notice = null;
    lastHandledId = null;
    lastHandledTitle = null;
    keyword = '';
    filter = WorkspaceProposalFilter.pending;
    kind = null;
    offset = 0;
    listScroll = 0;
    viewRevision++;
    unawaited(load());
  }

  @override
  void dispose() {
    _refresh.dispose();
    _closed = true;
    for (final state in _readingStates.values) {
      state.dispose();
    }
    _readingStates.clear();
    _passwords?.removeListener(_notify);
    _generation++;
    _drafts.clear();
    _positions.clear();
    _command = null;
    _passwordFillBefore = null;
    detail = null;
    results = null;
    catalog = null;
    readFailure = writeFailure = null;
    unawaited(_subscription.cancel());
    super.dispose();
  }
}
