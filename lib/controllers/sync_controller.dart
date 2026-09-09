import 'dart:async';
import 'package:flutter/material.dart';
import 'package:get/get.dart';
import 'package:generatormanagment/controllers/auth_controller.dart';
import 'package:generatormanagment/core/session_cache.dart';
import 'package:generatormanagment/controllers/billing_controller.dart';
import 'package:generatormanagment/controllers/branch_controller.dart';
import 'package:generatormanagment/controllers/core_controller.dart';
import 'package:generatormanagment/controllers/dashboard_controller.dart';
import 'package:generatormanagment/controllers/expense_controller.dart';
import 'package:generatormanagment/controllers/month_controller.dart';
import 'package:generatormanagment/controllers/reports_controller.dart';
import 'package:generatormanagment/controllers/settlement_controller.dart';
import 'package:generatormanagment/core/api_client.dart';
import 'package:generatormanagment/core/connectivity_service.dart';
import 'package:generatormanagment/core/logger.dart';
import 'package:generatormanagment/core/sync_service.dart';
import 'package:generatormanagment/data/db_helper.dart';
import 'package:generatormanagment/data/models/branch_model.dart';
import 'package:generatormanagment/views/widgets/sync_progress_overlay.dart';

/// Orchestrates offline-first sync: the app always reads/writes local SQLite;
/// whenever it's online (connectivity regained or a periodic tick) it pushes
/// pending local changes to the server mirror. If a LOT of data is pending it
/// asks the user before uploading; a small amount uploads silently.
class SyncController extends GetxController {
  final SyncService _sync = SyncService();
  final ConnectivityService _net = ConnectivityService();

  /// Above this many pending items, ask before uploading.
  static const int largeThreshold = 100;

  final pendingCount = 0.obs;
  final isSyncing = false.obs;
  final isPulling = false.obs;
  final lastSyncAt = RxnString();
  final lastPullAt = RxnString();
  /// P3: last upload failure reason (null = OK). 'plan' = server rejected sync
  /// for this plan/subscription; 'network' = offline/timeout. Lets the UI show
  /// WHY pending changes aren't uploading instead of a silent dead-end.
  final lastSyncError = RxnString();

  /// True when there are no local changes waiting to upload.
  bool get isUpToDate => pendingCount.value == 0;

  /// v11 (item 3): the billing month receipts are scoped to on a pull (login +
  /// updates). Other entities pull fully. Null when MonthController is absent.
  String? get _receiptsMonth {
    try {
      return Get.isRegistered<MonthController>()
          ? Get.find<MonthController>().selectedMonth.value
          : null;
    } catch (_) {
      return null;
    }
  }

  StreamSubscription<bool>? _netSub;
  Timer? _timer;
  Timer? _nudgeTimer;
  Worker? _monthWorker;
  bool _askOpen = false;

  /// Flash item 9: fire a sync shortly after a local write (debounced ~1.2s to
  /// coalesce bursts of writes into one push). Online + logged-in + sync-enabled
  /// → pushes promptly instead of waiting for the 30s heartbeat; offline it's a
  /// no-op (maybeAutoSync bails) so the AppBar keeps showing offline and the
  /// outbox holds the change until connectivity returns.
  void nudge() {
    _nudgeTimer?.cancel();
    _nudgeTimer = Timer(const Duration(milliseconds: 1200), maybeAutoSync);
  }

  /// Convenience: nudge the sync controller after a write, if it's registered.
  static void poke() {
    if (Get.isRegistered<SyncController>()) Get.find<SyncController>().nudge();
  }

  bool get _loggedIn =>
      Get.isRegistered<AuthController>() &&
      Get.find<AuthController>().isLoggedIn.value;

  /// True unless the active plan disables sync. When false the app stays in
  /// "offline-only" mode: local SQLite + outbox keep working, but we never hit
  /// the network (push/pull). Defaults to allowed when AuthController is absent.
  bool get _canSync =>
      !Get.isRegistered<AuthController>() ||
      Get.find<AuthController>().canSync;

  @override
  void onReady() {
    super.onReady();
    refreshPending();
    _netSub = _net.onStatusChange.listen((online) {
      if (online) {
        maybeAutoSync();
        // v45: a device that booted offline, or whose first restore was
        // interrupted, is restored as soon as connectivity returns.
        _resumeInitialSyncIfNeeded();
      }
    });
    // Periodic "sync new data" heartbeat.
    _timer = Timer.periodic(const Duration(seconds: 30), (_) => maybeAutoSync());
    maybeAutoSync();
    // v11 (item 3): when the billing month changes, pull that month's receipts
    // (other entities are already local) so its payments/history/reports
    // populate instead of staying empty. Silent + online-gated (pull no-ops
    // offline). Only when logged in.
    if (Get.isRegistered<MonthController>()) {
      _monthWorker = ever(Get.find<MonthController>().selectedMonth, (_) {
        if (_loggedIn) pull(silent: true);
      });
    }
  }

  /// v45 — re-run the full restore when it never completed on this device
  /// (the persisted flag is set only after EVERY page landed).
  Future<void> _resumeInitialSyncIfNeeded() async {
    try {
      if (!_loggedIn) return;
      if (await SessionCache().getInitialSyncDone()) return;
      await initialSync(silent: true);
    } catch (e) {
      Log.w('resume initial sync skipped: $e');
    }
  }

  @override
  void onClose() {
    _netSub?.cancel();
    _timer?.cancel();
    _nudgeTimer?.cancel();
    _monthWorker?.dispose();
    super.onClose();
  }

  Future<void> refreshPending() async {
    pendingCount.value = await _sync.pendingCount();
  }

  /// v25 WEDGE FIX (client side): drop outbox rows an ACCOUNTANT session can
  /// never push — the owner-only identity entities (`branches`, `accountants`).
  /// The device auto-creates the Main-branch row at app boot (ensureMain fires
  /// the sync trigger BEFORE anyone logs in); under an accountant JWT the
  /// backend rejects that row (403 ENTITY_FORBIDDEN), and one rejected row
  /// fails the WHOLE batch — so push always failed, pull (which pushes first)
  /// never ran, the dashboard showed zeros with "1 pending change" stuck
  /// forever, and the v17 logout guard blocked the wipe. These rows are
  /// device-local bootstrap artifacts; the owner's own device pushes the real
  /// ones. Runs before every accountant push/pull (cheap targeted DELETE —
  /// same direct-outbox precedent as the restore flows). The backend now also
  /// SKIPS such rows, so this is belt-and-braces for devices talking to an
  /// older backend.
  Future<void> _purgeAccountantForbiddenRows() async {
    try {
      if (!Get.isRegistered<AuthController>() ||
          !Get.find<AuthController>().isAccountant) {
        return;
      }
      final db = await DbHelper().database;
      await db.delete(
        'sync_outbox',
        where: "entity IN ('branches', 'accountants')",
      );
    } catch (_) {/* best-effort — never block a sync on the purge */}
  }

  /// v22 item 7: logout cleanup — forget the previous session's sync markers
  /// (timestamps + error banner) so the next account starts with a clean sync
  /// status instead of the previous account's, then re-read the (now empty)
  /// outbox count.
  Future<void> resetSessionState() async {
    lastSyncAt.value = null;
    lastPullAt.value = null;
    lastSyncError.value = null;
    try {
      await refreshPending();
    } catch (_) {}
  }

  /// Decides whether to sync silently, ask first, or skip.
  Future<void> maybeAutoSync() async {
    // Offline-only mode: the active plan disables sync — never auto-push.
    if (!_canSync) return;
    // Never push while a pull / branch-switch holds isPulling (audit: a
    // heartbeat push concurrent with a pull can resurrect a remotely-deleted
    // row or race the branch-switch clear).
    if (isSyncing.value || isPulling.value || _askOpen) return;
    await refreshPending();
    if (!_loggedIn || pendingCount.value == 0) return;
    if (!await _net.isOnline()) return;

    if (pendingCount.value > largeThreshold) {
      _askLargeUpload();
    } else {
      await syncNow(silent: true);
    }
  }

  void _askLargeUpload() {
    if (_askOpen) return;
    _askOpen = true;
    // P3: reset the latch on ANY dialog close (.then fires on confirm, cancel,
    // OR system-back). Previously a back-dismissed dialog left _askOpen=true,
    // which permanently blocked every future auto-sync (the stuck-pending bug).
    Get.defaultDialog(
      title: 'sync'.tr,
      middleText:
          '${pendingCount.value} ${'sync_pending_items'.tr}\n${'sync_confirm_large'.tr}',
      textConfirm: 'sync_now'.tr,
      textCancel: 'cancel'.tr,
      confirmTextColor: Colors.white,
      buttonColor: const Color(0xFF1565C0),
      onConfirm: () {
        Get.back();
        syncNow();
      },
      onCancel: () {},
    ).then((_) => _askOpen = false);
  }

  /// Pushes pending changes now. [silent] (auto-sync) suppresses the result
  /// snackbar so the 30s heartbeat doesn't spam; the manual button passes
  /// silent:false to surface the outcome. Either way the failure REASON is kept
  /// in [lastSyncError] so the UI can explain stuck pending (P3).
  Future<void> syncNow({bool silent = false, bool showOverlay = true}) async {
    // Offline-only mode: sync is disabled by the active plan — do nothing.
    if (!_canSync) return;
    // Don't push while a pull / branch-switch is in flight (see maybeAutoSync).
    if (isSyncing.value || isPulling.value) return;
    if (!await _net.isOnline()) {
      lastSyncError.value = 'network';
      if (!silent) Get.snackbar('sync'.tr, 'online_only'.tr);
      return;
    }
    isSyncing.value = true;
    // R7b: only a LARGE upload blocks the UI with the overlay; small auto-sync
    // batches (every 30s) push silently with no overlay flicker.
    // [showOverlay] is false when a caller (e.g. logout) already owns the
    // SyncProgress overlay — otherwise this push's own hide() in finally would
    // close the caller's overlay early (the overlay is a single-latch singleton).
    final bool big = showOverlay && pendingCount.value > largeThreshold;
    try {
      if (big) SyncProgress.show('sync_uploading'.tr);
      await _purgeAccountantForbiddenRows(); // v25: drop unpushable rows first
      await _sync.push();
      lastSyncAt.value = DateTime.now().toIso8601String();
      lastSyncError.value = null; // success clears any prior error
    } on ApiException catch (e) {
      Log.e('sync failed', e);
      final code =
          (e.body is Map) ? ((e.body as Map)['code']?.toString() ?? '') : '';
      if (e.statusCode == 403 && code == 'FEATURE_DISABLED') {
        // The OWNER's ACTIVE plan genuinely disables sync — not transient.
        lastSyncError.value = 'plan';
        if (!silent) Get.snackbar('sync'.tr, 'sync_disabled_plan'.tr);
      } else if (e.statusCode == 401 ||
          (e.statusCode == 403 && code == 'BLOCKED')) {
        // v18: a 401 (stale/invalid token) or a 403 BLOCKED means the SESSION
        // is dead — NOT a plan limit. This is what wrongly showed "sync not
        // available in your plan" and left the user stuck. Recover via the auth
        // recheck, which signs out to the login screen (involuntary logout: it
        // KEEPS local data + the outbox), so a fresh token is issued and the
        // pending changes push after re-login.
        // v25: ONLY those two mean session-death. Other 403s (ENTITY_FORBIDDEN /
        // PERMISSION_DENIED / BRANCH_FORBIDDEN — the server rejecting a pushed
        // record) were falling in here via isAuthError (any 401/403) and showed
        // a false "session expired" on every heartbeat while the token was fine.
        lastSyncError.value = 'auth';
        if (!silent) Get.snackbar('sync'.tr, 'session_expired_relogin'.tr);
        try {
          if (Get.isRegistered<AuthController>()) {
            await Get.find<AuthController>().recheckSession();
          }
        } catch (_) {/* best-effort recovery */}
      } else {
        // Network/timeout (statusCode==0) or server hiccup — keep quiet and
        // retry on the next tick (offline-first); record the reason.
        lastSyncError.value = 'network';
        if (!silent) Get.snackbar('sync'.tr, 'sync_failed'.tr);
      }
    } catch (e) {
      Log.e('sync failed', e);
      lastSyncError.value = 'network';
      if (!silent) Get.snackbar('sync'.tr, 'sync_failed'.tr);
    } finally {
      if (big) SyncProgress.hide();
      isSyncing.value = false;
      await refreshPending();
    }
  }

  /// Pulls this account's latest data from the server into local SQLite. Any
  /// pending local changes are pushed first so they aren't lost, then the server
  /// copy is applied (server wins). Used by the dashboard "update" button and
  /// after clearing local data / signing in on a new device.
  /// v45 — the INITIAL / FULL sync for a new or empty device: every entity
  /// and ALL receipts, paged, under the blocking overlay, with retries — and
  /// it WAITS for an in-flight heartbeat instead of silently returning (the
  /// post-login pull used to be skipped whenever `isSyncing` happened to be
  /// true, leaving the device signed in with an empty database). Used after
  /// login, by the restore flows, and by bootstrap() when the local DB is
  /// empty. The heartbeat's month-scoped pull is untouched.
  Future<bool> initialSync({bool silent = false}) async {
    if (!_canSync) return false;
    // Wait (bounded) for any running push/pull rather than giving up.
    for (int i = 0; i < 40 && (isPulling.value || isSyncing.value); i++) {
      await Future.delayed(const Duration(milliseconds: 250));
    }
    if (isPulling.value || isSyncing.value) return false;
    // v45 review — SINGLE-FLIGHT: while we waited, another caller may have
    // completed the restore (a connectivity burst queues several of these).
    // Re-read the persisted flag and skip rather than walking the mirror again.
    final bool emptyNow = await _sync.isLocalEmpty();
    if (!emptyNow && await SessionCache().getInitialSyncDone()) return true;
    // Claim the slot BEFORE the online await (review: a check-then-await gap
    // let a second pull start in between).
    isPulling.value = true;
    if (!await _net.isOnline()) {
      isPulling.value = false;
      return false;
    }
    bool ok = false;
    try {
      if (!silent) SyncProgress.show('initial_sync'.tr);
      await _purgeAccountantForbiddenRows();
      // 🚨 v45 review — A FAILED PUSH MUST ABORT THE RESTORE on a device that
      // still holds data. `pullFull()` applies the mirror with
      // ConflictAlgorithm.replace (server wins) and does NOT clear the
      // pre-existing outbox rows, so pulling after a failed push overwrites
      // every unpushed local edit AND then re-pushes the reverted row — the
      // edit is lost on every device. This is exactly why the pre-v45 `pull()`
      // and `switchBranch` keep the push inside the same try. An EMPTY device
      // is the one safe exception: it has nothing to lose and is the
      // new-device case this whole path exists for.
      bool pushFailed = false;
      try {
        await _sync.push();
      } catch (e) {
        pushFailed = true;
        if (emptyNow) {
          Log.w('initialSync: push failed on an EMPTY device, restoring: $e');
        } else {
          Log.e('initialSync: push failed — restore ABORTED to protect '
              'unsynced local edits', e);
        }
      }
      // Belt and braces: even a "successful" push that left rows behind means
      // local work is not safe on the server yet.
      if (!emptyNow &&
          (pushFailed || await _sync.pendingCount() > 0)) {
        return false; // flag stays unset -> the resume path retries later
      }
      for (int attempt = 1; attempt <= 3 && !ok; attempt++) {
        try {
          _lastPulledCount = await _sync.pullFull();
          ok = true;
        } catch (e) {
          Log.e('initialSync attempt $attempt failed', e);
          if (attempt < 3) await Future.delayed(Duration(seconds: 2 * attempt));
        }
      }
      if (ok) {
        lastPullAt.value = DateTime.now().toIso8601String();
        // Re-establish the branch context on the restored data (review: the
        // branch was resolved BEFORE the sync and never refreshed). An
        // accountant is confined to its assigned branch; an owner keeps the
        // current selection.
        try {
          if (Get.isRegistered<BranchController>() &&
              Get.isRegistered<AuthController>()) {
            final acc = Get.find<AuthController>().account.value;
            final String? target = acc?.role == 'accountant'
                ? acc?.branchId
                : Get.find<BranchController>().currentBranch.value?.id;
            await Get.find<BranchController>().reloadAndActivate(target);
          }
        } catch (e) {
          Log.w('initialSync: branch re-activation skipped: $e');
        }
        await _reloadAppData();
      }
    } finally {
      if (!silent) SyncProgress.hide();
      isPulling.value = false;
      await refreshPending();
      if (!silent) {
        Get.snackbar('sync'.tr,
            ok ? '${'pulled_records'.tr}: $_lastPulledCount' : 'sync_failed'.tr);
      }
    }
    return ok;
  }

  Future<void> pull({bool silent = false}) async {
    // Offline-only mode: pull is disabled by the active plan — do nothing.
    if (!_canSync) return;
    if (isPulling.value || isSyncing.value) return;
    if (!await _net.isOnline()) {
      if (!silent) Get.snackbar('sync'.tr, 'online_only'.tr);
      return;
    }
    isPulling.value = true;
    try {
      // R7b: a pull can be large — block the UI with a progress overlay so it
      // can't be interrupted mid-apply (the silent auto-pull stays invisible).
      // Inside the try so even a failure to show can't strand isPulling.
      if (!silent) SyncProgress.show('sync_updating'.tr);
      // Preserve local changes first. Push unconditionally — the cached
      // pendingCount can be stale (refreshed only on the heartbeat); push()
      // early-returns when the outbox is truly empty.
      await _purgeAccountantForbiddenRows(); // v25: drop unpushable rows first
      await _sync.push();
      final n = await _sync.pull(receiptsMonth: _receiptsMonth);
      lastPullAt.value = DateTime.now().toIso8601String();
      await _reloadAppData();
      _lastPulledCount = n;
    } catch (e) {
      Log.e('pull failed', e);
      _pullFailed = true;
    } finally {
      // Close the overlay FIRST, then surface the result snackbar — a snackbar
      // shown before the close makes Get.isDialogOpen read false and the
      // overlay would stay stuck.
      if (!silent) SyncProgress.hide();
      isPulling.value = false;
      await refreshPending();
      if (!silent) {
        if (_pullFailed) {
          Get.snackbar('sync'.tr, 'sync_failed'.tr);
        } else {
          Get.snackbar('sync'.tr, '${'pulled_records'.tr}: $_lastPulledCount');
        }
      }
      _pullFailed = false;
    }
  }

  // Scratch state for pull() result reporting after the overlay is closed.
  int _lastPulledCount = 0;
  bool _pullFailed = false;

  /// R7: switch the active branch by CLEARING all local data and PULLING the
  /// account's data fresh from the server, then activating the selected branch.
  /// A blocking progress overlay (R7b) keeps the UI safe during the heavy
  /// push/clear/pull. Offline / sync-disabled falls back to a local-only switch
  /// (offline-first must never strand the user with an empty branch).
  Future<void> switchBranch(Branch? target) async {
    // R8: accountants are confined to their assigned branch — never switch
    // (defense-in-depth; the UI also hides the switcher for accountants).
    if (Get.isRegistered<AuthController>() &&
        Get.find<AuthController>().isAccountant) {
      return;
    }
    final branchCtrl = Get.find<BranchController>();
    // No-op when re-selecting the current context.
    if (target?.id == branchCtrl.currentBranch.value?.id) return;

    // Offline / plan-disabled: keep working offline — switch locally only.
    if (!_canSync || !await _net.isOnline()) {
      await branchCtrl.setBranch(target);
      Get.snackbar('branches'.tr, 'branch_switch_offline'.tr);
      return;
    }
    if (isSyncing.value || isPulling.value) return;

    isPulling.value = true;
    bool switchFailed = false;
    try {
      SyncProgress.show('branch_switch_saving'.tr);
      // 1. Preserve any unsynced local changes BEFORE the destructive clear.
      //    Push UNCONDITIONALLY — never trust the cached pendingCount here: it
      //    is only refreshed on the 30s heartbeat, so a row written seconds ago
      //    would be wiped if we gated on the stale 0. push() cheaply
      //    early-returns when the outbox is genuinely empty, and if it throws
      //    we go to catch and never clear (no data loss).
      await _sync.push();
      // 2. Wipe ALL local data, then 3. pull the account mirror fresh.
      SyncProgress.update('branch_switch_clearing'.tr);
      await _sync.deleteLocalData();
      SyncProgress.update('branch_switch_pulling'.tr);
      try {
        await _sync.pullFull(); // v45: a restore needs EVERY month
      } catch (_) {
        // One retry so a transient failure doesn't strand an empty DB.
        await _sync.pullFull(); // v45: a restore needs EVERY month
      }
      lastPullAt.value = DateTime.now().toIso8601String();
      // 4. Re-establish branches and activate the selected one (fires every
      //    controller's ever(currentBranch) reload against the fresh data).
      await branchCtrl.reloadAndActivate(target?.id);
      await _reloadAppData();
    } catch (e) {
      Log.e('branch switch failed', e);
      // Best effort: still activate the chosen branch so the user isn't stuck.
      await branchCtrl.setBranch(target);
      // v22 item 8: buffer the failure — the snackbar fires AFTER the overlay
      // hides (a snackbar makes Get.isDialogOpen read false, which used to rely
      // on hide()'s raw-navigator fallback to close the overlay).
      switchFailed = true;
    } finally {
      SyncProgress.hide();
      isPulling.value = false;
      await refreshPending();
    }
    if (switchFailed) {
      Get.snackbar('sync'.tr, 'sync_failed'.tr);
    }
  }

  /// v12 (item 4): wipe EVERY local table (used by logout — "delete all local
  /// data without exception"). Mirror untouched; the next login re-pulls.
  Future<void> deleteAllLocalData() async {
    try {
      await _sync.wipeAllLocalData();
    } finally {
      await refreshPending();
    }
  }

  /// Clears all local business data (boards/subscribers/receipts/…) and the
  /// pending outbox. The server mirror is untouched, so [pull] restores it.
  /// [silent] suppresses the snackbar + the app-data reload (used by the
  /// logout-wipe path, where the session is about to be torn down anyway).
  Future<void> deleteLocalData({bool silent = false}) async {
    try {
      await _sync.deleteLocalData();
      if (!silent) {
        await _reloadAppData();
        Get.snackbar('settings'.tr, 'local_data_deleted'.tr);
      }
    } catch (e) {
      Log.e('delete local failed', e);
      if (!silent) Get.snackbar('error'.tr, '$e');
    } finally {
      await refreshPending();
    }
  }

  /// v21: public refresh of the in-app lists/dashboard (used after a local
  /// backup IMPORT so the imported boards/circuits/subscribers appear at once).
  Future<void> reloadAppData() => _reloadAppData();

  /// Refresh the in-memory app state after a pull / local wipe so the UI updates.
  Future<void> _reloadAppData() async {
    try {
      if (Get.isRegistered<DashboardController>()) {
        await Get.find<DashboardController>().loadStats();
      }
      // Also refresh the shared lists so boards/subscribers reflect the pull.
      if (Get.isRegistered<CoreController>()) {
        final core = Get.find<CoreController>();
        await core.loadBoards();
        await core.loadSubscribers();
      }
      // Refresh the billing price cache too, else the Monthly Pricing card and
      // the collect-payment discount preview stay stale after a pull (audit).
      if (Get.isRegistered<BillingController>()) {
        final b = Get.find<BillingController>();
        await b.loadMonthPrice(b.selectedMonth.value);
      }
      // v11: refresh the accountant wallet so an owner's settlement approval (or
      // new collections) shows after a pull, not only on screen reopen.
      if (Get.isRegistered<SettlementController>()) {
        await Get.find<SettlementController>().load();
      }
      // v35 audit (item 9, staleness): pulled receipts/expenses land in SQLite
      // but the alive Reports + Expenses tabs were never told — "update now"
      // must refresh EVERY stat-bearing controller.
      if (Get.isRegistered<ReportsController>()) {
        await Get.find<ReportsController>().loadReport();
      }
      if (Get.isRegistered<ExpenseController>()) {
        await Get.find<ExpenseController>().loadExpenses();
      }
    } catch (_) {}
  }
}
