# Flash v45 — tasks

Legend: ✅ done · ⏳ pending. Constraint: **surgical, additive; nothing else changes.**
Coupled code was edited directly; agents were used for read-only mapping + adversarial review.

## Lane A — schema + shared SQL (`lib/data/db_helper.dart`)

- ✅ A1 `version: 16`; new table `subscriber_history` (id, subscriber_id, month, amps,
  active, created_at, updated_at) in BOTH `_onCreate` (before `_createSyncInfra`) and a v16
  `_onUpgrade` branch; registered in `syncedTables`; `_createV45Indexes`. **No existing
  table altered.**
- ✅ A2 `DbHelper.effectiveAmps()` / `activeAtMonth()` (+ `…Param` twins) — shared SQL.

## Lane B — money queries (`lib/data/repositories/core_repositories.dart`)

- ✅ B1 `s.amps * mp.price_per_amp` → `effectiveAmps()` at all 5 sites + the remaining-sum
  aggregate + amps-by-status; month-scoped `ampsByCategory`/`ampsByBranchCategory` use the
  parameterised twin (month bound FIRST); `_paymentStatusFrom` and `_activeInMonthSql`
  also require `activeAtMonth` (callers bind the month once more, appended LAST).
- ✅ B2 `SubscriberHistoryRepository` (new): `hasAny`, `inForce`, `effectiveAmpsFor`,
  `activeAt`, `effectiveAmpsBySubscriber`, `upsert`, `recordAmpsChange`, `deactivateFrom`.

## Lane C — controllers

- ✅ C1 `CoreController.updateSubscriber`: an amps change writes (selected month, new) plus
  a `'0000-00'` baseline on the first change; the v37 edit lock is untouched.
- ✅ C2 `CoreController.deleteSubscriber`: selected month settled → refuse
  (`delete_blocked_settled_month`); settled history elsewhere → deactivate from the selected
  month; else hard delete exactly as before.
- ✅ C3 `CoreController.dueFor` (`_rowAmps`) + `BillingController.getDueAmount`: amps in force.
- ✅ C4 `SyncRepository.pullPage`; `SyncService.pullFull` (paged, one transaction per page,
  ALL receipt months) + `isLocalEmpty` + `_applyRecords` shared apply path.
- ✅ C5 `SyncController.initialSync` (overlay, 3 retries, waits out an in-flight sync,
  re-activates the branch on success); used by login (owner + accountant, visible on an
  empty device), branch switch, delete-local-data, profile switch, and `bootstrap()`.

## Lane D — views + i18n

- ✅ D1 `add_subscriber_screen.dart`: "new amps apply from this month onward" after an edit.
- ✅ D2 `translations.dart`: `initial_sync`, `amps_effective_from`,
  `delete_blocked_settled_month`, `subscriber_deactivated_from` in BOTH maps.

## Lane E — backend + panel

- ✅ E1 `syncController.js`: `subscriber_history` in `SYNCED_ENTITIES` + `ENTITY_PERMISSION`
  (`subscribers`); `pull` gains `limit`/`cursor`/`nextCursor` (+ `BAD_CURSOR`); no params →
  byte-identical; both paths `.lean()`.
- ✅ E2 `accountController.js` `buildDashboard`: amps-in-force + active-at-month twin over
  the mirrored history rows (`totalAmps`, per-subscriber due, `activeInMonth`).
- ✅ E3 `public/admin/index.html`: `SYNC_COLUMNS.subscriber_history`.
- ✅ E4 `API_CONTRACT.md`: paging, entity, permission.

## Lane M — read-only mapping fleet (`wf_9a338d2b-8f6`, 5 angles, 20 causes) — folded in

- ✅ M1 **Legacy `monthly_prices` mirror rows** (pre-v5 month-keyed, NULL pk; v5 two-part
  ids) re-materialised and multiplied on every pull → duplicate/stale prices. `_applyRecords`
  now skips a record whose pk is missing/differs from `localId`, and a `monthly_prices` id
  without two `|`; `pullFull` cleans local rows of those shapes.
- ✅ M2 **Interrupted full restore was never resumed** (partial pages committed →
  `isLocalEmpty()` false → bootstrap did nothing). Persisted `initial_sync_done` flag
  (`SessionCache`, set only after every page, cleared by every wipe, best-effort);
  `bootstrap()` resumes on `empty || !done`; the connectivity listener resumes when online.
- ✅ M3 **Accountant login persisted a Main-branch fallback after a FAILED restore** → device
  scoped to the wrong (empty) branch for good. Branch activated only after a successful
  restore; `initialSync` re-activates the branch on success for every path.
- ✅ M4 **Profile switch (switch-to-owner) still used the month-scoped `pull()` after a
  wipe** → migrated to `initialSync`.
- ✅ M5 `initialSync` claims `isPulling` BEFORE the online await (check-then-await gap).
- ✅ M6 Backend pull hydrated full Mongoose docs → `.lean()` on both paths.
- ✔ **Cured by the full pull** (no code): receipt numbers re-minted on a new device; the
  lifetime wallet / settlement cap computed from one month of receipts.
- ✳ **Deliberately NOT changed (pre-existing, outside the three requirements):** accountant
  branch reassignment/deletion never re-scopes the device; owner login always activates
  Main; legacy NULL-branch rows invisible in branch-scoped lists; the offline profile switch
  wipes before its local credential check; a new device's boot-time default `branches/main`
  row can overwrite the owner's real Main. Recorded here for a later batch.

## Lane F — tests + docs

- ✅ F1 `test/v45_effective_amps_test.dart` (6): schema/trigger smoke; amps from the selected
  month onward; chain; legacy no-history; month-level deactivation across lists/counts/
  aggregates; `isLocalEmpty`.
- ✅ F2 `backend/test/v45_sync.test.mjs` (3): paged walk == unpaged set across ALL receipt
  months + `BAD_CURSOR`; entity accepted / accountant permission; dashboard twin (amps per
  month, deactivation).
- ✅ F3 `MILESTONES.md`, `CLAUDE.md` (v16 + restore rule), `specs/flash-v45/`.

## Lane R — adversarial review (`wf_0e1b0d6f-e14`: 10 dimensions, 70 raw findings)

The verify phase hit a model usage limit (176/220 agents died), so only findings 0-10 were
voted; 58 were UNVERIFIED (not refuted) and were triaged by hand after the run was resumed.
7 confirmed + 19 high-severity unverified collapsed into these distinct defects — **all
introduced by v45 itself**, every one fixed and regression-tested.

- ✅ R1 **`initialSync` swallowed a failed push, then ran the server-wins full restore**
  (6 reports, 3/3 votes). `pullFull` applies with `ConflictAlgorithm.replace` and does NOT
  clear pre-existing outbox rows, so every unpushed local edit was overwritten *and then
  re-pushed as the stale mirror copy* — permanent loss. The pre-v45 `pull()`/`switchBranch`
  keep the push inside the same try; `initialSync` now does too: a push failure (or a
  non-zero `pendingCount` after it) **aborts** on a non-empty device, leaving the flag unset
  so the resume path retries. An EMPTY device is the one exception — nothing to lose.
- ✅ R2 **Upgrade day re-downloaded the entire mirror behind the splash spinner** on every
  existing device, every launch, until it succeeded. `initial_sync_done` is now tri-state
  (`getInitialSyncDoneRaw`): `null` = never recorded → on a non-empty DB **adopt it**
  (stamp true, pull nothing); `false` = genuinely interrupted → resume in the **background**;
  empty DB → restore visibly. It never blocks the splash on a device that has data.
- ✅ R3 **A connectivity burst ran the full restore 2-4x back-to-back.** `initialSync`
  re-reads the persisted flag after its wait loop and returns early (single-flight).
- ✅ R4 🚨 **The month lock only checked the SELECTED month, but a v45 change propagates to
  every month >= M** — October settled + September selected + delete meant October was
  silently emptied; the same for an amps edit. `_billingEditLocked` gained `atOrAfter`, used
  by the amps branch of `updateSubscriber` and by `deleteSubscriber`, so either is refused
  when ANY month at-or-after the selected one is settled. (The v37 lock keeps its meaning.)
- ✅ R5 **The Dart twins ignored `active`** — a month-deactivated subscriber still showed a
  RED unpaid dot with a due in the lists, and the detail screen still offered collection.
  `getDueAmount`/`hasPriceFor` return not-billable, `dueFor` returns null, and the new
  `inactiveAtMonthIds` puts the row in the neutral (grey) state.
- ✅ R6 **`paymentCountsByBoard` never got the predicate** — the board badge counted a
  deactivated subscriber as unpaid forever.
- ✅ R7 **The receipt snapshotted the LIVE amps while the due used the history amps** — a
  printed receipt that contradicted its own total. `ampsSnapshot` now uses the effective amps.
- ✅ R8 **A deactivated socket could never be re-let** (`isCircuitTaken`/`takenCircuitIds`
  keyed on the global `status`). Both accept an optional `activeInMonth`, passed by the
  caller (a repository must not read `MonthController`); omitted means pre-v45 behaviour.
- ✅ R9 **The active rule sat OUTSIDE the receipt safety valve** in `_paymentStatusFrom` and
  `_activeInMonthSql` — a subscriber an older client had billed vanished from BOTH the paid
  and unpaid lists. Now `(activation AND active) OR has-a-valid-receipt`, the same order the
  backend's `activeInMonth` already used. Caught by a regression test, not by reading.
- ✅ R10 **Accountant branch confinement became conditional on the restore succeeding** — a
  security boundary. `reloadAndActivate(acc.branchId)` is unconditional again.
- ✅ R11 **The amps notice fired before `Get.back()`** — GetX closed the snackbar instead of
  popping, stranding the user on the edit form. Folded into the success message.
- ✅ R12 **`delete_blocked_settled_month` surfaced as a raw key** (the generic `catch`
  printed `$e`); the detail screen now catches `ValidationException` like the edit screen.
- ✅ R13 **`activeAtMonth()` read `mp.month` from a LEFT JOIN** (5 reports) — in a month with
  NO price row `mp.month` is NULL, so the predicate degraded to "active" and a deactivated
  subscriber reappeared in the UNPAID list for every not-yet-priced month (that branch fires
  precisely because the price is NULL). Both sites now use the BOUND-month twin.
- ✅ R14 **An amps edit at a month AFTER a deactivation silently re-activated the
  subscriber** — `upsert` defaulted a new row to `active = 1`; it now INHERITS the state in
  force, so re-activation must be explicit.
- ✅ R15 **The arrears notice listed months at-or-after a deactivation** as outstanding.
- ✅ R16 **A deactivation was reported as "subscriber deleted"** and the dedicated
  `subscriber_deactivated_from` string was dead; `deleteSubscriber` now reports which path
  it took and the detail screen says the right thing.
- ✅ R17 **An account whose MIRROR is empty got the blocking overlay and a "pulled records:
  0" snackbar on EVERY launch** — a completed restore that applied 0 records has finished;
  the flag is now checked before the empty-DB probe.
- ✳ Recorded, not changed (pre-existing, outside the three requirements): accountant branch
  reassignment never re-scopes a device; owner login always activates Main; legacy
  NULL-branch rows invisible in branch-scoped lists; the offline profile switch wipes before
  its credential check; a new device's default `branches/main` row can overwrite the real one.

## Gate

- ✅ `flutter analyze` 0 errors / 0 warnings (55 pre-existing infos)
- ✅ `flutter test` — **125** (112 baseline + 13)
- ✅ `cd backend && npm test` — **190** (187 baseline + 3)
- ✅ panel inline JS `node --check`
- ✅ adversarial review fleet — all confirmed + hand-triaged findings fixed
- ✅ `flutter build apk --release` against the Flash API default

> 🚨 Deploy order: **backend first, then the APK** (new sync entity → unknown entity 400s
> the whole push batch, and `pull()` pushes first).
