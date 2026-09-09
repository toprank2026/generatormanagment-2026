import 'package:get/get.dart';
import 'package:uuid/uuid.dart';
import 'package:generatormanagment/data/db_helper.dart';
import 'package:generatormanagment/data/models/core_models.dart';
import 'package:generatormanagment/data/repositories/billing_repositories.dart';
import 'package:generatormanagment/data/repositories/core_repositories.dart';
import 'package:generatormanagment/data/repositories/subscriber_history_repository.dart';
import 'package:generatormanagment/data/repositories/settlement_repository.dart';
import 'package:generatormanagment/controllers/billing_controller.dart';
import 'package:generatormanagment/controllers/dashboard_controller.dart';
import 'package:generatormanagment/controllers/reports_controller.dart';
import 'package:generatormanagment/controllers/sync_controller.dart';
import 'package:generatormanagment/controllers/auth_controller.dart';
import 'package:generatormanagment/controllers/branch_controller.dart';
import 'package:generatormanagment/controllers/month_controller.dart';

class CoreController extends GetxController {
  final BoardRepository _boardRepo = BoardRepository();
  final CircuitRepository _circuitRepo = CircuitRepository();
  final SubscriberRepository _subscriberRepo = SubscriberRepository();
  final ReceiptRepository _guardReceiptRepo = ReceiptRepository();
  final SettlementRepository _guardSettleRepo = SettlementRepository();
  final AuthController _auth = Get.find();
  final BranchController _branch = Get.find();

  // Boards, circuits and subscribers are SHARED across all accountants (the
  // owner's common customer base), so their reads/deletes are never scoped by
  // accountant — only receipts/expenses are per-accountant (see billing/reports).
  // They ARE, however, scoped by the active BRANCH (full isolation): reads pass
  // the active branch id and creates stamp it.

  /// Active-branch read scope (null = consolidated / All branches).
  String? get _branchScope => _branch.scopeBranchId;

  var boards = <Board>[].obs;
  var circuits = <Circuit>[].obs; // Currently selected board's circuits
  var subscribers = <Subscriber>[].obs;
  var isLoading = false.obs;

  // v22 item 2: ids of subscribers PAID for the selected month (one query per
  // list load, not per row) — every list row paints its green/red dot from it.
  final Set<String> paidIds = <String>{};
  // v42 item 5: subscribers NOT YET active in the selected accounting month
  // (added in a later month). Their row dot is NEUTRAL grey instead of a false
  // red "unpaid" — they simply do not belong to this month's billing yet.
  final Set<String> notYetActiveIds = <String>{};
  // v22 item 9: circuit id → display name, so rows show their جوزة without N+1.
  final Map<String, String> circuitNames = <String, String>{};
  // v34 item 6: board id → display name — the subscriber row shows its BOARD
  // above the جوزة (same batch-map pattern, no per-row queries).
  final Map<String, String> boardNames = <String, String>{};
  // v22 item 10: board id → (paid, unpaid) subscriber counts for the selected
  // month (one GROUP BY query per boards load) — shown under each board name.
  final Map<String, ({int paid, int unpaid})> boardPaidCounts =
      <String, ({int paid, int unpaid})>{};
  // v26 item 2: per-subscriber COVERAGE (cash+discount) for the selected month
  // and the month's per-branch category prices — so every list row can show
  // the amount still to collect, with zero per-row queries.
  final Map<String, double> _rowCoverage = <String, double>{};
  // v45: per-row amps IN FORCE for the selected month (history).
  final Map<String, double> _rowAmps = <String, double>{};
  // v45 review: ids INACTIVE for the selected month (month-level delete).
  final Set<String> _rowInactive = <String>{};
  final SubscriberHistoryRepository _historyRepo = SubscriberHistoryRepository();
  final Map<String, Map<String, double>> _rowPricesByBranch =
      <String, Map<String, double>>{};
  // v27 item 1: total amps of the board whose subscriber list is showing.
  final boardAmpsTotal = 0.0.obs;

  /// Refreshes the row metadata (paid-ids set + circuit-name map + coverage +
  /// prices) for the active branch + globally-selected month. Called on page-1
  /// list loads.
  Future<void> _loadRowMeta() async {
    try {
      final month = Get.find<MonthController>().selectedMonth.value;
      final paid = await _subscriberRepo.paidSubscriberIds(
          month: month, branchId: _branchScope);
      final allCircuits =
          await _circuitRepo.getAllInBranch(branchId: _branchScope);
      final allBoards = await _boardRepo.getAll(branchId: _branchScope);
      final coverage = await _subscriberRepo.coverageBySubscriber(
          month: month, branchId: _branchScope);
      final histAmps = await _historyRepo.effectiveAmpsBySubscriber(month);
      final inactive = await _subscriberRepo.inactiveAtMonthIds(
          month: month, branchId: _branchScope);
      final prices = await MonthlyPriceRepository().pricesForMonthByBranch(month);
      // v42 item 5: everything in scope minus everything active this month.
      final notYet = await _subscriberRepo.notYetActiveIds(
          month: month, branchId: _branchScope);
      paidIds
        ..clear()
        ..addAll(paid);
      notYetActiveIds
        ..clear()
        ..addAll(notYet)
        // v45 review: a month-deactivated subscriber gets the same NEUTRAL
        // treatment as a not-yet-active one (grey dot, no accusation).
        ..addAll(inactive);
      circuitNames
        ..clear()
        ..addEntries(allCircuits.map((c) => MapEntry(c.id, c.name)));
      boardNames
        ..clear()
        ..addEntries(allBoards.map((b) => MapEntry(b.id, b.name)));
      _rowCoverage
        ..clear()
        ..addAll(coverage);
      _rowAmps
        ..clear()
        ..addAll(histAmps);
      _rowInactive
        ..clear()
        ..addAll(inactive);
      _rowPricesByBranch
        ..clear()
        ..addAll(prices);
    } catch (_) {/* row badges are best-effort; the list itself still loads */}
  }

  /// v26 item 2: the amount still to collect from [sub] for the selected month
  /// (due = amps × its category's price − coverage, clamped at 0). Returns null
  /// when the month has NO price for the subscriber's branch+category (not yet
  /// billable — the row hides the line; the no-price banner explains why).
  /// Same price/coverage rules as the paid/unpaid dot, so the two never
  /// contradict each other on a row.
  double? dueFor(Subscriber sub) {
    final branchKey = sub.branchId ?? DbHelper.kMainBranchId;
    final price = _rowPricesByBranch[branchKey]?[
        SubscriberCategory.normalize(sub.category)];
    if (price == null) return null;
    // v45 review: a subscriber deactivated from this month onward is not part
    // of its billing — no due line (the row renders like a not-yet-active one).
    if (_rowInactive.contains(sub.id)) return null;
    // v45: the amps in force for the selected month, else the live value.
    final due = (_rowAmps[sub.id] ?? sub.amps) * price - (_rowCoverage[sub.id] ?? 0);
    return due < 0 ? 0 : due;
  }

  // Pagination (subscribers). Large page (R1/D1): effectively "show all" for
  // normal data sizes; infinite scroll (loadMore) still loads the rest at scale.
  static const int itemsPerPage = 100;
  var currentPage = 1.obs;
  var hasNextPage = false.obs;
  var isMoreLoading = false.obs;
  // Keep track of current query to maintain state across pages
  String? _currentQuery;
  // Active category-tab filter (R5): null = All categories. Preserved across
  // pages so loadMore keeps the same category.
  String? _currentCategory;
  // v23 item 7: which subscriber-list VARIANT is currently loaded, so the shared
  // `loadMore` continues the right one. Exactly one of these is non-null at a
  // time; both null = the plain "All subscribers" list.
  String? _currentFilter; // 'paid' | 'unpaid' | null
  String? _currentBoardId; // board-scoped list | null

  // Pagination (boards) — large page (R1): show all for normal sizes.
  static const int boardsPerPage = 100;
  var boardsPage = 1.obs;
  var boardsHasNext = false.obs;
  var isBoardsMoreLoading = false.obs;

  // Pagination (circuits) — large page (R1): show all for normal sizes.
  static const int circuitsPerPage = 100;
  var circuitsPage = 1.obs;
  var circuitsHasNext = false.obs;
  var isCircuitsMoreLoading = false.obs;
  // Keep track of current board to maintain state across pages
  String? _currentCircuitsBoardId;

  @override
  void onInit() {
    super.onInit();
    // Re-scope lists when the acting user changes (owner <-> accountant).
    ever(_auth.currentUser, (_) {
      loadBoards();
      loadSubscribers();
    });
    // Re-scope lists when the active branch switches (full system-context swap).
    ever(_branch.currentBranch, (_) {
      loadBoards();
      loadSubscribers();
    });
  }

  @override
  void onReady() {
    super.onReady();
    loadBoards();
  }

  // Helper to refresh the stat-bearing controllers when data changes.
  void _refreshDashboard() {
    if (Get.isRegistered<DashboardController>()) {
      Get.find<DashboardController>().loadStats();
    }
    // v35 audit (item 9, staleness): the Reports tab is kept alive by the
    // IndexedStack and reads the SAME data (subscribers/amps/receipts) — a
    // board/circuit/subscriber write must recompute it too, or it shows stale
    // figures until a manual pull-to-refresh.
    if (Get.isRegistered<ReportsController>()) {
      Get.find<ReportsController>().loadReport();
    }
    // item 9: every board/circuit/subscriber write funnels through here (loads
    // don't), so this is the choke point to auto-sync after a write (online).
    SyncController.poke();
  }

  // --- Boards ---
  Future<void> loadBoards({int page = 1}) async {
    if (page == 1) {
      isLoading.value = true;
      boards.clear();
    } else {
      isBoardsMoreLoading.value = true;
    }

    boardsPage.value = page;

    try {
      // v22 item 10: refresh the per-board paid/unpaid counts with page 1
      // (best-effort — the grid still renders without the badges).
      if (page == 1) {
        try {
          final month = Get.find<MonthController>().selectedMonth.value;
          final counts = await _subscriberRepo.paymentCountsByBoard(
              month: month, branchId: _branchScope);
          boardPaidCounts
            ..clear()
            ..addAll(counts);
        } catch (_) {}
      }
      // Fetch one extra item to check if there is a next page
      final result = await _boardRepo.getAll(
        limit: boardsPerPage + 1,
        offset: (page - 1) * boardsPerPage,
        accountantId: null,
        branchId: _branchScope,
      );

      List<Board> newItems;
      if (result.length > boardsPerPage) {
        boardsHasNext.value = true;
        newItems = result.sublist(0, boardsPerPage);
      } else {
        boardsHasNext.value = false;
        newItems = result;
      }

      if (page == 1) {
        boards.assignAll(newItems);
      } else {
        boards.addAll(newItems);
      }
    } finally {
      isLoading.value = false;
      isBoardsMoreLoading.value = false;
    }
    update();
  }

  void loadMoreBoards() {
    if (boardsHasNext.value &&
        !isBoardsMoreLoading.value &&
        !isLoading.value) {
      loadBoards(page: boardsPage.value + 1);
    }
  }

  Future<void> addBoard(String name, String? code, {String? accountantId}) async {
    final branch = _branch.writeBranchId;
    // R1: reject a duplicate board name within the branch.
    if (await _boardRepo.nameExists(name, branchId: branch)) {
      throw ValidationException('duplicate_board_name');
    }
    Board b = Board(
      id: const Uuid().v4(),
      name: name,
      code: code,
      accountantId: accountantId ?? _auth.scopeAccountantId, // item 5: link to creator
      branchId: branch,
      // v20: stamp creation time so boards sort in true creation order (the
      // list orders by created_at; without this the column would be NULL).
      createdAt: DateTime.now().toUtc().toIso8601String(),
    );
    await _boardRepo.insert(b);
    loadBoards();
    _refreshDashboard();
    update();
  }

  Future<void> updateBoard(Board b) async {
    // R1: reject a name that collides with ANOTHER board in the same branch.
    if (await _boardRepo.nameExists(b.name,
        branchId: b.branchId ?? _branch.writeBranchId, exceptId: b.id)) {
      throw ValidationException('duplicate_board_name');
    }
    await _boardRepo.update(b);
    loadBoards();
    _refreshDashboard();
    update();
  }

  /// v35 item 5 (delete guard): true when any VALID receipt in the delete
  /// scope is INSIDE an active (pending|approved) settlement — its cash was
  /// already requested/handed over, so cascade-deleting it would drop the
  /// wallet's Collected while Settled stays, driving the balance negative
  /// (the confirmed −520,000 production incident). Same lock rule as receipt
  /// reversal ([BillingController.isLockedBySettlement]).
  Future<bool> _deleteScopeSettlementLocked({
    String? subscriberId,
    String? circuitId,
    String? boardId,
  }) async {
    try {
      final receipts = await _guardReceiptRepo.validReceiptsForDeleteScope(
        subscriberId: subscriberId,
        circuitId: circuitId,
        boardId: boardId,
      );
      final cache = <String, String?>{};
      for (final r in receipts) {
        final acct = r.accountantId;
        if (acct == null || acct.isEmpty) continue;
        final method = r.paymentMethod == 'card' ? 'card' : 'cash';
        final key = '$acct|$method';
        if (!cache.containsKey(key)) {
          cache[key] = await _guardSettleRepo.lastActiveRequestAt(acct, method);
        }
        if (BillingController.isLockedBySettlement(
            lastActiveRequestAt: cache[key], issuedAt: r.issuedAt)) {
          return true;
        }
      }
      return false;
    } catch (_) {
      // Fail CLOSED: if the guard itself errors, refuse the delete rather than
      // risk erasing settled money.
      return true;
    }
  }

  /// v35 item 5: returns false (and deletes nothing) when the board's cascade
  /// would erase receipts already inside a settlement.
  Future<bool> deleteBoard(String id) async {
    if (await _deleteScopeSettlementLocked(boardId: id)) return false;
    await _boardRepo.delete(id, accountantId: null);
    loadBoards();
    _refreshDashboard();
    update();
    return true;
  }

  // --- Circuits ---
  Future<void> loadCircuits(String boardId, {int page = 1}) async {
    if (page == 1) {
      isLoading.value = true;
      circuits.clear();
    } else {
      isCircuitsMoreLoading.value = true;
    }

    _currentCircuitsBoardId = boardId;
    circuitsPage.value = page;

    try {
      // Fetch one extra item to check if there is a next page
      final result = await _circuitRepo.getByBoardId(
        boardId,
        limit: circuitsPerPage + 1,
        offset: (page - 1) * circuitsPerPage,
        accountantId: null,
        branchId: _branchScope,
      );

      List<Circuit> newItems;
      if (result.length > circuitsPerPage) {
        circuitsHasNext.value = true;
        newItems = result.sublist(0, circuitsPerPage);
      } else {
        circuitsHasNext.value = false;
        newItems = result;
      }

      if (page == 1) {
        circuits.assignAll(newItems);
      } else {
        circuits.addAll(newItems);
      }
    } finally {
      isLoading.value = false;
      isCircuitsMoreLoading.value = false;
    }
    update();
  }

  void loadMoreCircuits() {
    if (circuitsHasNext.value &&
        !isCircuitsMoreLoading.value &&
        !isLoading.value &&
        _currentCircuitsBoardId != null) {
      loadCircuits(_currentCircuitsBoardId!, page: circuitsPage.value + 1);
    }
  }

  Future<void> addCircuit(String boardId, String name, String? phase,
      {String? accountantId}) async {
    final branch = _branch.writeBranchId;
    // R1: reject a duplicate feed/circuit name within the same board.
    if (await _circuitRepo.nameExists(name, boardId, branchId: branch)) {
      throw ValidationException('duplicate_circuit_name');
    }
    Circuit c = Circuit(
      id: const Uuid().v4(),
      boardId: boardId,
      name: name,
      phase: phase,
      accountantId: accountantId ?? _auth.scopeAccountantId, // item 5: link to creator
      branchId: branch,
      // v20: stamp creation time so circuits sort in true creation order.
      createdAt: DateTime.now().toUtc().toIso8601String(),
    );
    await _circuitRepo.insert(c);
    loadCircuits(boardId);
    _refreshDashboard();
    update();
  }

  /// v41 item 2 — OPTIONAL bulk creation: circuits named [from]..[to]
  /// (inclusive, plain sequential numbers) on [boardId]. The single-add path
  /// above is untouched. Numbers whose name already exists on the board are
  /// SKIPPED (never an error — safe to re-run a partial range). Returns the
  /// created/skipped counts. Range is capped at [bulkRangeMax] per call.
  static const int bulkRangeMax = 500;

  Future<({int created, int skipped})> addCircuitsRange(
      String boardId, int from, int to, String? phase) async {
    // Defense-in-depth (review): the UI validates too, but the cap is
    // enforced here as promised — overflow-proof form (from ≥ 0, to ≥ from
    // ⇒ the subtraction can't wrap, unlike `to - from + 1`).
    if (from < 0 || to < from || to - from >= bulkRangeMax) {
      throw ValidationException('bulk_range_too_large');
    }
    final branch = _branch.writeBranchId;
    // One query instead of N nameExists roundtrips: bulk names are pure
    // digits, so trimmed comparison matches the TRIM+NOCASE rule exactly.
    final existing = (await _circuitRepo.getByBoardId(boardId,
            branchId: branch))
        .map((c) => c.name.trim())
        .toSet();
    int created = 0, skipped = 0;
    try {
      for (int n = from; n <= to; n++) {
        final name = '$n';
        if (existing.contains(name)) {
          skipped++;
          continue;
        }
        await _circuitRepo.insert(Circuit(
          id: const Uuid().v4(),
          boardId: boardId,
          name: name,
          phase: (phase == null || phase.isEmpty) ? null : phase,
          accountantId: _auth.scopeAccountantId,
          branchId: branch,
          // v20 rule: creation stamp keeps the grid in true creation order —
          // sequential stamps preserve the numeric order of the range.
          createdAt: DateTime.now().toUtc().toIso8601String(),
        ));
        created++;
      }
    } finally {
      // Review: refresh even on a mid-loop failure so partially created
      // circuits are visible immediately (the skip rule makes re-runs safe).
      loadCircuits(boardId);
      _refreshDashboard();
      update();
    }
    return (created: created, skipped: skipped);
  }

  /// v35 item 5: returns false (and deletes nothing) when the circuit's
  /// cascade would erase receipts already inside a settlement.
  Future<bool> deleteCircuit(String id, String boardId) async {
    if (await _deleteScopeSettlementLocked(circuitId: id)) return false;
    await _circuitRepo.delete(id, accountantId: null);
    loadCircuits(boardId);
    _refreshDashboard();
    update();
    return true;
  }

  // --- Subscribers ---
  Future<void> loadSubscribers(
      {String? query, int page = 1, String? category}) async {
    if (page == 1) {
      isLoading.value = true;
      subscribers.clear();
    } else {
      isMoreLoading.value = true;
    }

    _currentQuery = query;
    _currentCategory = category;
    _currentFilter = null; // v23: "All" mode — loadMore continues getAll
    _currentBoardId = null;
    currentPage.value = page;

    try {
      // v22 items 2+9: refresh the paid-dot set + circuit-name map with page 1.
      if (page == 1) await _loadRowMeta();
      // Fetch one extra item to check if there is a next page
      final result = await _subscriberRepo.getAll(
        query: query,
        limit: itemsPerPage + 1,
        offset: (page - 1) * itemsPerPage,
        accountantId: null,
        branchId: _branchScope,
        category: category, // R5: category-tab filter (null = all)
      );

      List<Subscriber> newItems;
      if (result.length > itemsPerPage) {
        hasNextPage.value = true;
        newItems = result.sublist(0, itemsPerPage);
      } else {
        hasNextPage.value = false;
        newItems = result;
      }

      if (page == 1) {
        subscribers.assignAll(newItems);
      } else {
        subscribers.addAll(newItems);
      }
    } finally {
      isLoading.value = false;
      isMoreLoading.value = false;
    }
    update();
  }

  /// v23 item 7: paginate whichever subscriber-list VARIANT is on screen. The
  /// three loaders keep `_currentFilter`/`_currentBoardId` mutually exclusive,
  /// so this dispatches the correct next-page loader.
  void loadMore() {
    if (!hasNextPage.value || isMoreLoading.value || isLoading.value) return;
    final next = currentPage.value + 1;
    if (_currentBoardId != null) {
      loadBoardSubscribers(_currentBoardId!, query: _currentQuery, page: next);
    } else if (_currentFilter != null) {
      loadFilteredSubscribers(_currentFilter!,
          category: _currentCategory, query: _currentQuery, page: next);
    } else {
      loadSubscribers(
          query: _currentQuery, page: next, category: _currentCategory);
    }
  }

  Future<void> addSubscriber(Subscriber sub) async {
    // Stamp the active branch (full isolation): the view doesn't know about
    // branches, so the controller assigns the new subscriber to the current one.
    sub.branchId ??= _branch.writeBranchId;
    // item 5: link a subscriber created by an accountant to that accountant.
    sub.accountantId ??= _auth.scopeAccountantId;
    // v22 item 5: stamp creation time so subscribers sort in true creation
    // order (the lists order by created_at; without this it would be NULL).
    sub.createdAt ??= DateTime.now().toUtc().toIso8601String();
    // v42 item 5: stamp the FIRST BILLED MONTH from the global TARIFF month —
    // not the wall clock — so the subscriber is billed from the month the owner
    // is actually working in (a September subscriber entered in August while
    // browsing September bills from September, consistent with v40's
    // future-month billing). It is what keeps five subscribers added in month 9
    // out of month 8's unpaid list.
    sub.billingStartMonth ??= Get.find<MonthController>().selectedMonth.value;
    await _validateSubscriber(sub); // R7/R8 — throws ValidationException
    await _subscriberRepo.insert(sub);
    loadSubscribers(); // Refresh list if showing all
    _refreshDashboard();
    update();
  }

  Future<void> updateSubscriber(Subscriber sub) async {
    // item 5 (review fix): preserve the ORIGINAL creator's accountant_id on edit
    // (the edit form doesn't carry it) instead of wiping it to null. v22: same
    // for created_at, or editing would wipe it and break creation ordering.
    // v35 audit BUG 1: same for branch_id — the form omits it, and the old
    // `??= writeBranchId` silently MOVED a subscriber edited from the
    // consolidated (All-branches) view into the MAIN branch (its receipts/
    // board/circuit stayed behind → due reset, lists/counts corrupted).
    // v37: the original row is now fetched ALWAYS — the validator needs it to
    // know which fields actually changed.
    final orig = await _subscriberRepo.getById(sub.id);
    sub.accountantId ??= orig?.accountantId;
    sub.createdAt ??= orig?.createdAt;
    // v42 item 5: an EDIT must never move a subscriber's first billed month —
    // the edit form doesn't carry it, and re-stamping it from the currently
    // selected month would retroactively erase the subscriber from the months
    // it was already billed in. Preserve the original, always.
    sub.billingStartMonth ??= orig?.billingStartMonth;
    sub.branchId ??= orig?.branchId;
    // Last resort for legacy rows that never carried a branch.
    sub.branchId ??= _branch.writeBranchId;
    await _validateSubscriber(sub, exceptId: sub.id, orig: orig);
    // v37 item 3: a BILLING-RELEVANT edit (amps / subscription type) is blocked
    // while the subscriber has a receipt of the CURRENT month inside an ACTIVE
    // settlement — changing the due after the money was settled would corrupt
    // the settled figures. Name/phone/board fixes stay allowed.
    if (orig != null &&
        (sub.amps != orig.amps ||
            SubscriberCategory.normalize(sub.category) !=
                SubscriberCategory.normalize(orig.category))) {
      // v45: an amps change applies from the selected month ONWARD, so a
      // settled LATER month would be re-priced too — check the whole range.
      if (await _billingEditLocked(sub,
          atOrAfter: sub.amps != (orig.amps))) {
        throw ValidationException('edit_blocked_settled');
      }
    }
    // v45: an amps change applies from the SELECTED month onward. The history
    // row for that month is written (plus, the first time, a baseline row that
    // pins the previous value for every earlier month), so no earlier month is
    // ever re-priced. `subscribers.amps` still holds the current value.
    if (orig != null && sub.amps != orig.amps) {
      final String month = Get.find<MonthController>().selectedMonth.value;
      await _historyRepo.recordAmpsChange(
        subscriberId: sub.id,
        month: month,
        previousAmps: orig.amps,
        newAmps: sub.amps,
      );
    }
    await _subscriberRepo.update(sub);
    loadSubscribers();
    _refreshDashboard();
    update();
  }

  /// v37 item 3: true when [sub] has a valid receipt of the CURRENT global
  /// month inside an ACTIVE (pending|approved) settlement — the same lock rule
  /// as receipt reversal. OWNER DECISION (v37b): the lock covers ONLY the
  /// current month — once the month rolls forward, amps/type edits are allowed
  /// again (accepted trade-off: such an edit retroactively changes a past
  /// month's derived due). The month filter is applied in Dart over the
  /// no-branch-clause scope query, so legacy NULL-branch receipts stay
  /// covered. Fail-OPEN (an edit is recoverable, unlike a delete): a guard
  /// error must not brick all editing.
  ///
  /// v45 review — [atOrAfter]: a v45 amps change or month-level deactivation
  /// takes effect from the selected month ONWARD, so it also rewrites every
  /// LATER month. Those two call sites must therefore refuse when ANY month
  /// at-or-after the selected one is settled, not just the selected one
  /// (otherwise: October settled, September selected, delete -> October is
  /// silently emptied). The v37 lock keeps its exact original meaning
  /// (`atOrAfter: false`).
  Future<bool> _billingEditLocked(Subscriber sub,
      {bool atOrAfter = false}) async {
    try {
      final month = Get.find<MonthController>().selectedMonth.value;
      final receipts = (await _guardReceiptRepo.validReceiptsForDeleteScope(
              subscriberId: sub.id))
          .where((r) => atOrAfter
              ? r.month.compareTo(month) >= 0
              : r.month == month);
      final cache = <String, String?>{};
      for (final r in receipts) {
        final acct = r.accountantId;
        if (acct == null || acct.isEmpty) continue;
        final method = r.paymentMethod == 'card' ? 'card' : 'cash';
        final key = '$acct|$method';
        if (!cache.containsKey(key)) {
          cache[key] =
              await _guardSettleRepo.lastActiveRequestAt(acct, method);
        }
        if (BillingController.isLockedBySettlement(
            lastActiveRequestAt: cache[key], issuedAt: r.issuedAt)) {
          return true;
        }
      }
      return false;
    } catch (_) {
      return false;
    }
  }

  /// R8 (unique name, per branch) + R7 (one active subscriber per socket, per
  /// branch). Throws [ValidationException] with a translation key for the UI.
  ///
  /// v37 items 1/2: on an EDIT ([orig] given), the name check runs ONLY when
  /// the name changed and the circuit check ONLY when the circuit changed. A
  /// pre-existing data duplicate (e.g. the deleted-then-recreated subscriber
  /// incident, where two rows share one circuit) used to block an unrelated
  /// AMPS edit with a misleading 'circuit_in_use' error — and only after a
  /// pull had brought the twin row in, so it looked like an online-only bug.
  /// New subscribers ([orig] null) keep both checks unconditionally.
  Future<void> _validateSubscriber(Subscriber sub,
      {String? exceptId, Subscriber? orig}) async {
    // v35 audit BUG 4: amps must be POSITIVE — 0 made the subscriber
    // permanently "paid" (due 0) and a negative SUBTRACTED from total-amps /
    // expected, silently corrupting the report totals.
    if (sub.amps.isNaN || sub.amps <= 0) {
      throw ValidationException('amps_invalid');
    }
    final branch = sub.branchId ?? _branch.writeBranchId;
    // Exact trimmed compare (review fix): a Dart toLowerCase() fold disagreed
    // with SQLite's ASCII-only NOCASE for accented names — any textual change
    // (even case-only) re-runs the duplicate check; only a truly unchanged
    // name skips it.
    final bool nameChanged =
        orig == null || sub.name.trim() != orig.name.trim();
    if (nameChanged &&
        await _subscriberRepo.nameExists(sub.name,
            branchId: branch, exceptId: exceptId)) {
      throw ValidationException('duplicate_name');
    }
    final bool circuitChanged = orig == null || sub.circuitId != orig.circuitId;
    if (circuitChanged &&
        await _subscriberRepo.isCircuitTaken(sub.circuitId,
            activeInMonth: Get.find<MonthController>().selectedMonth.value,
            branchId: branch, exceptId: exceptId)) {
      throw ValidationException('circuit_in_use');
    }
  }

  /// v45 review — true when the LAST [deleteSubscriber] call deactivated the
  /// subscriber from the selected month instead of hard-deleting them, so the
  /// UI can say what actually happened ("deactivated from this month onward"
  /// rather than "deleted").
  bool lastDeleteDeactivated = false;

  /// v35 item 5: returns false (and deletes nothing) when the subscriber has
  /// receipts already inside a settlement (the −520,000 wallet incident).
  Future<bool> deleteSubscriber(String id) async {
    // v45: the lock is at the ACCOUNTING-MONTH level, never the subscriber.
    //  1. the SELECTED month is settled for this subscriber -> refused
    //     (October's settled data must stay exactly as it is);
    //  2. otherwise, if some EARLIER month was settled -> the subscriber is
    //     DEACTIVATED from the selected month onward (a history row), so
    //     October keeps them and November+ no longer bill them;
    //  3. no settled history at all -> hard delete, exactly as before.
    final Subscriber? current = await _subscriberRepo.getById(id);
    // v45 review — a deactivation from the selected month also empties every
    // LATER month, so refuse when ANY month at-or-after it is settled.
    if (current != null &&
        await _billingEditLocked(current, atOrAfter: true)) {
      throw ValidationException('delete_blocked_settled_month');
    }
    if (await _deleteScopeSettlementLocked(subscriberId: id)) {
      if (current == null) return false;
      final String month = Get.find<MonthController>().selectedMonth.value;
      await _historyRepo.deactivateFrom(
        subscriberId: id,
        month: month,
        currentAmps: current.amps,
      );
      // Keep the subscriber row itself (its earlier months depend on it);
      // touch updated_at so the change syncs alongside the history row.
      await _subscriberRepo.update(current);
      loadSubscribers();
      _refreshDashboard();
      update();
      lastDeleteDeactivated = true; // v45 review: report the real outcome
      return true;
    }
    lastDeleteDeactivated = false;
    await _subscriberRepo.delete(id, accountantId: null);
    loadSubscribers();
    _refreshDashboard();
    update();
    return true;
  }

  /// Paid/Unpaid list. v23 item 7: paginated with the canonical fetch-(N+1)
  /// pattern (was loading ALL matching rows at once — a crash risk at scale).
  Future<void> loadFilteredSubscribers(String filter,
      {String? category, String? query, int page = 1}) async {
    if (page == 1) {
      isLoading.value = true;
      subscribers.clear();
    } else {
      isMoreLoading.value = true;
    }
    _currentFilter = filter; // v23: paid/unpaid mode
    _currentBoardId = null;
    _currentQuery = query;
    _currentCategory = category;
    currentPage.value = page;
    try {
      // The globally-selected month (R9) drives paid/unpaid; the price is
      // category-aware and resolved inside the query (per subscriber's
      // category), so no single price is needed here.
      final String month = Get.find<MonthController>().selectedMonth.value;
      if (page == 1) await _loadRowMeta(); // v22 items 2+9
      final result = await _subscriberRepo.getByPaymentStatus(
        month: month,
        isPaid: filter == 'paid',
        accountantId: null,
        branchId: _branchScope,
        category: category, // R5: category-tab filter (null = all)
        query: query, // v22 item 1: search composes with paid/unpaid
        limit: itemsPerPage + 1,
        offset: (page - 1) * itemsPerPage,
      );
      final List<Subscriber> newItems;
      if (result.length > itemsPerPage) {
        hasNextPage.value = true;
        newItems = result.sublist(0, itemsPerPage);
      } else {
        hasNextPage.value = false;
        newItems = result;
      }
      if (page == 1) {
        subscribers.assignAll(newItems);
      } else {
        subscribers.addAll(newItems);
      }
    } catch (e) {
      print("Error loading filtered subscribers: $e");
    } finally {
      isLoading.value = false;
      isMoreLoading.value = false;
    }
    update();
  }

  /// Board-scoped list. v23 item 7: paginated (was unbounded).
  Future<void> loadBoardSubscribers(String boardId,
      {String? query, int page = 1}) async {
    if (page == 1) {
      isLoading.value = true;
      subscribers.clear();
    } else {
      isMoreLoading.value = true;
    }
    _currentBoardId = boardId; // v23: board mode
    _currentFilter = null;
    _currentQuery = query;
    currentPage.value = page;
    try {
      if (page == 1) {
        await _loadRowMeta(); // v22 items 2+9
        // v27 item 1: board total amps (ignores search — it's the whole board).
        boardAmpsTotal.value = await _subscriberRepo.sumAmpsByBoard(boardId,
            branchId: _branchScope);
      }
      final result = await _subscriberRepo.getByBoard(
        boardId,
        accountantId: null,
        branchId: _branchScope,
        query: query, // v22 item 1: search composes with the board scope
        limit: itemsPerPage + 1,
        offset: (page - 1) * itemsPerPage,
      );
      final List<Subscriber> newItems;
      if (result.length > itemsPerPage) {
        hasNextPage.value = true;
        newItems = result.sublist(0, itemsPerPage);
      } else {
        hasNextPage.value = false;
        newItems = result;
      }
      if (page == 1) {
        subscribers.assignAll(newItems);
      } else {
        subscribers.addAll(newItems);
      }
    } finally {
      isLoading.value = false;
      isMoreLoading.value = false;
    }
    update();
  }
}
