# Flash v45 — plan

## Approach — extend, never restructure

1. **Sync (bug fix).** Keep the engine (triggers/outbox/drain) untouched. Add an
   optional, backward-compatible page walk to the pull endpoint and wrapper, and
   one new controller entry point (`initialSync`) that the existing login,
   branch-switch and empty-DB paths call. Heartbeat behaviour is unchanged.
2. **Month-level lock.** The edit lock is already month-scoped; only the delete
   guard changes, and only its *decision* (refuse / deactivate-from-month /
   hard delete). The guard queries themselves are reused as they are.
3. **Effective-dated amps.** One new synced table; two shared SQL expressions
   substituted where `s.amps` is priced today; Dart and backend twins so every
   surface agrees. `subscribers.amps` keeps its meaning as "the current value".

## Process

Direct code reads (done) → spec → small read-only fleet on the sync bug's blind
spots → implement directly (coupled money code) → tests → adversarial review
(10 dimensions × 3 refutation lenses) → fix → APK → table.

## Risks called out

- New sync entity ⇒ **backend must deploy before the APK** (unknown entity 400s
  the whole push batch; `pull()` pushes first).
- A v42a device in the field ignores `subscriber_history` on pull (unknown
  entity → skipped), so it keeps pricing every month on `subscribers.amps` —
  the pre-v45 behaviour, no worse than today. Update devices together.
- Every twin (`effectiveAmps` SQL, `effectiveAmpsParam`, Dart, backend) must
  use the identical rule: greatest `month ≤ M`, tie-break `updated_at`, `id`.
- Deactivation is a history row, never a column on `subscribers`.
