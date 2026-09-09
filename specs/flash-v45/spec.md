# Flash v45 — new-device sync, month-level lock, effective-dated amps

Base: **v42a** (`5ece74f`; `main` at `62e0600` after the v43–v44 revert).
Constraint from the owner: **surgical changes only — keep all other code and
structure exactly as it is.** Every change below is additive; no existing
table is altered, no engine is rewritten, no screen is restructured.

## 1. New-device sync: data appears empty although the server has it

### Root causes (read from the code, each one independently sufficient)

| # | Mechanism | Where |
|---|---|---|
| 1a | **Every pull is month-scoped for receipts.** `SyncController.pull()` always passes `receiptsMonth`, so a brand-new device receives every entity in full **except receipts, which arrive for the selected month only**. Every earlier month reads as unpaid, arrears are wrong, receipt history and the lifetime wallet are empty. | `sync_controller.dart` `pull()` / `_receiptsMonth`; backend `pull` `receiptsMonth` clause |
| 1b | **The post-login pull is silently skipped.** `pull()` returns without doing anything when `isPulling \|\| isSyncing` (a 30-s heartbeat or a nudge can be mid-flight), when offline, or when the plan flag says no — and nothing retries. The device is left signed in with an empty DB. | `sync_controller.dart` `pull()` early returns; `auth_controller.dart` login |
| 1c | **A cached session never pulls.** `bootstrap()` only calls `/auth/me`. Any device that is signed in but has an empty local DB (interrupted first pull, delete-local-data, a failed restore, OS-cleared storage) opens "normally" with no data and never self-heals. | `auth_controller.dart` `bootstrap()` |
| 1d | **The backend returns the whole mirror in one response** with no paging; the client timeout is 20 s. A large account fails the entire pull and stays empty. | `syncController.js` `pull` (`find(filter).sort(...)`), `api_config.dart` timeout |

### Fix (additive)

- **Backend** `GET /api/sync/pull` gains optional `limit` (≤ 1000) + `cursor`
  (the last `_id` of the previous page, ascending `_id` — stable, unlike
  `updatedAt`). Response adds `nextCursor` when a further page exists. **No
  params → byte-identical to today.**
- **App** `SyncRepository.pull` passes `limit`/`cursor` through and returns
  `nextCursor`. `SyncService.pull` gains `{bool full = false}`: when true it
  omits `receiptsMonth` and **walks every page**, applying each page in its
  own transaction (bounded request size → never the 20 s timeout). Existing
  callers/behaviour untouched.
- **App** `SyncController.initialSync()` — the full pull under the blocking
  overlay with two retries, which **waits** for an in-flight heartbeat instead
  of returning. Used (i) after every login (owner and accountant), (ii) by the
  branch switch and delete-local-data restores, and (iii) from `bootstrap()`
  when the device is signed in **and the local business DB is empty**
  (`SyncService.isLocalEmpty()`), so an empty device self-heals on launch.
  Heartbeat pulls stay exactly as they are (cheap, month-scoped).

## 2. Lock at the accounting-month level, never the subscriber level

- The **edit** lock (v37 `_billingEditLocked`) is already month-scoped: a
  billing-relevant edit is refused only when the SELECTED month is settled
  for that subscriber. Kept as-is.
- The **delete** guard is subscriber-wide: `_deleteScopeSettlementLocked`
  refuses forever once ANY month was settled. v45 makes delete month-aware:
  1. selected month settled for this subscriber → **refused**
     (`delete_blocked_settled_month`) — October stays intact;
  2. otherwise, if the subscriber has settled receipts in some earlier month →
     the subscriber is **deactivated from the selected month onward** (a
     `subscriber_history` row with `active = 0`), so October keeps them and
     November+ no longer bills them — "deletable normally from November";
  3. no settled history at all → hard delete exactly as today.
- With #3, an edit made in November never touches October, so the v37
  "accepted trade-off" (a later amps edit re-pricing a past month) is gone.

## 3. Amperage changes apply from the selected month onward

New synced table **`subscriber_history`** (`id`, `subscriber_id`, `month`
= effective-from `'YYYY-MM'`, `amps`, `active` 0/1, `created_at`,
`updated_at`). SQLite **15 → 16**; a NEW TABLE, never a column on
`subscribers` (see the `CLAUDE.md` pull-reset gotcha).

- Value in force for month M = the row with the greatest `month ≤ M`; with
  no rows at all the subscriber's own `amps` / `status` apply (legacy rows keep
  their exact meaning — nothing is backfilled).
- **On an amps edit at selected month M**: if the subscriber has no history
  yet, a baseline row (`'0000-00'`, old amps) is written first so every earlier
  month keeps the old value; then (M, new amps). `subscribers.amps` is also set
  to the new value (display + months after the last row). Name/phone/board
  edits never touch history.
- `DbHelper.effectiveAmps()` and `DbHelper.activeAtMonth()` — two shared SQL
  expressions (read the month from the joined `monthly_prices` alias, no bind
  parameter) dropped into every raw money query; Dart twins for the detail
  screen and the list row. Backend `buildDashboard` gets the same twin over the
  mirrored `subscriber_history` rows so the owner panel agrees.
- Receipts already snapshot `amps_snapshot` at issue time — unchanged.

### Core rule honoured

> Each accounting month preserves the data approved for it. A change affects
> the selected month and later months only; history is never recalculated.

## Deploy order

`subscriber_history` is a **new sync entity**: an unknown entity 400s the
whole push batch and `pull()` pushes first. **Backend first, then the APK.**
