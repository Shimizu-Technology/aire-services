# AIRE payroll calendar and cutoff contract

**Schema version:** `1.0`  
**Timezone:** `Pacific/Guam`  
**Schedule owner:** Cornerstone Payroll  
**Time and cutoff owner:** AIRE Services

This contract lets Cornerstone publish AIRE's operator-facing payroll schedule while keeping the actual cutoff dependable inside AIRE. AIRE does not need Cornerstone to be online when a cutoff occurs.

## Regular-period policy

- Regular periods are semimonthly: the 1st–15th and the 16th–last day of the month.
- The cutoff occurs seven calendar days before the pay date in `Pacific/Guam`.
- Cornerstone supplies the exact cutoff time with an explicit UTC offset. This leaves the time-of-day and any approved holiday/weekend handling configurable without weakening the T-7 rule.
- A published period cannot overlap another period.
- A period may be revised only before its current cutoff. Revisions are sequential and their history is append-only.
- The database independently enforces the Guam T-7 date, non-overlap, and post-cutoff schedule lock.

## Authentication

All endpoints require `X-Shared-Secret` or `X-Payroll-Shared-Secret`. AIRE fails closed with `503 Service Unavailable` when its expected secret is not configured.

## Publish or revise a period

`PUT /api/v1/payroll/calendar_periods/:external_pay_period_id`

```json
{
  "schema_version": "1.0",
  "start_date": "2026-10-01",
  "end_date": "2026-10-15",
  "pay_date": "2026-10-25",
  "cutoff_at": "2026-10-18T17:00:00+10:00",
  "time_zone": "Pacific/Guam",
  "cutoff_days_before": 7,
  "schedule_version": 1,
  "publication_id": "f17a0aeb-cf06-45af-83c9-f0460bbc92be"
}
```

The first publication must use version `1`. Each revision must use a version greater than the current one (a gap is allowed; see Admin lock times) and a new UUID `publication_id`. Repeating the same publication ID and content is idempotent. Reusing an ID for different content, publishing a stale version, overlapping another period, or changing a period at or after cutoff returns `409 Conflict`.

## Admin lock times

Cornerstone Payroll owns each period's lock time. By default it is the policy cutoff (17:00 Guam, seven days after the previous regular payday). An admin can lock now or move it; Cornerstone records the change and republishes the period as the next schedule version with these extra fields:

```json
{
  "cutoff_at": "2026-11-21T12:00:00+10:00",
  "cutoff_source": "override",
  "policy_cutoff_at": "2026-11-22T17:00:00+10:00",
  "cutoff_override": {
    "override_id": "6f1d4c1e-6a52-4a7e-9f3e-1d2b3c4d5e6f",
    "action": "change",
    "reason": "Thanksgiving payroll run",
    "set_at": "2026-11-18T09:00:00+10:00",
    "set_by": { "name": "Chels", "system": "cornerstone_payroll", "role": "org_admin" },
    "previous_cutoff_at": "2026-11-22T17:00:00+10:00"
  }
}
```

`spec/fixtures/files/aire_cutoff_override_publication.json` pins the full payload in both repositories.

- `cutoff_source` is `policy` or `override`. Older publications omit it and are treated as `policy`. A `policy` publication keeps the strict policy check: a moved `cutoff_at` is rejected.
- An `override` must carry `policy_cutoff_at` (which must satisfy the policy) and `cutoff_override` with a reason, an action (`lock_now` or `change`) and who set it. It applies only to `scheduled` locks.
- An overridden `cutoff_at` must be no earlier than 00:00 Guam on the day after the period ends, and no later than 23:59 Guam two days before the pay date.
- `cutoff_at` must be in the future, except for `lock_now`, which AIRE accepts up to 30 minutes after its instant and then queues finalization at once.
- A late `lock_now` takes the finalization advisory lock and is refused (409) if a manual allocation revision, late-hours (supplemental) batch entry or settlement case event was recorded after its instant for entries overlapping the period, or for cases routed to it. Until it arrived AIRE showed the earlier lock, so such a claim passed the pending-cutoff guard, but the batch frozen at the instant would not see it. Cornerstone shows the refusal; pressing Lock now again gives a fresh instant. If that lock can't be taken within 5 seconds, or PostgreSQL breaks a deadlock, AIRE answers `503 Service Unavailable` with `Retry-After: 60` instead. That is not a refusal: Cornerstone retries the same publication.
- `schedule_version` must be greater than the current version. A gap is allowed: Cornerstone skips a version AIRE refused, and each publication is a complete snapshot. An older or equal version is still refused, and a known `publication_id` replays before any time check. A version above 2147483647 is refused with `422`.
- Reset publishes the policy cutoff again with `cutoff_source: "policy"`.
- The database enforces the same rules: the policy date check uses `policy_cutoff_at` when present, so `cutoff_days` keeps its policy meaning; `check_payroll_calendar_period_cutoff_override` enforces the bounds; and the post-cutoff guard also freezes the override columns.

Everything downstream reads the effective `cutoff_at`: the finalizer, the batch contract cutoff, `next_scheduled_cutoff_at`, the cutoff notice, and approval reminders (a lock moved to another day gets its own reminders).

### Reopening a lock

Cornerstone Payroll can reopen a scheduled lock that AIRE already finalized, so managers get more time before the hours go to the regular run. It republishes the period as the next schedule version with `cutoff_source: "override"` and `cutoff_override.action: "reopen"`, which must also carry `supersedes_payroll_batch_id` (the finalized batch's public id) and the new `cutoff_at`. `spec/fixtures/files/aire_lock_reopen_publication.json` pins the payload in both repositories. There is no contract version bump: an AIRE build without this change refuses the unknown action and field (422), so the old batch stands.

AIRE refuses a reopen in three ways:

- **422, invalid publication.** A malformed reopen (no `supersedes_payroll_batch_id`, a batch id on another action, a new cutoff that has already passed, or another field the publisher rejects) is an `ArgumentError`, like any invalid publication.
- **409, wrong state.** The period isn't `finalized` under a scheduled lock, its batch isn't the one named, the batch was already reopened, the period was already reopened twice, the new cutoff isn't later than the current one, or the publication also changes a field a reopen keeps (dates, pay date, time zone, cutoff rule and days, previous regular pay date, lock mode or activation date). Later revisions of a reopened period can't move its dates either, because its replaced batch keeps holding them. These messages say what's wrong; they don't carry the suffix below.
- **409, claimed hours.** Something already depends on the locked hours. The message ends "so this lock can't be reopened. Use Pay late hours instead." That covers a batch- or entry-level processing receipt (Cornerstone imported or processed it), a later live regular batch, or a manual paycheck (allocation revision), late-hours payment (supplemental entry or late-hours retirement), owner payment report or human settlement change recorded for the period's hours after the lock. A routing change counts as human unless AIRE recorded it as automatic (`routing_source`), whatever its reason text says.

Applying it, in one transaction:

1. The batch row is locked (finalization advisory lock first, 5 seconds, then `503` with `Retry-After: 60`; the lock order is publisher lock, period row, batch advisory lock, batch row). The outbox send lock is then taken exclusively without waiting; if any finalized-batch event is being sent right now, AIRE answers `503` and Cornerstone retries.
2. An append-only `payroll_batch_supersessions` row records the batch, reason, actor, previous and new cutoff, schedule version and publication id. The batch itself is never changed or deleted.
3. The period returns to `scheduled` with no batch. Settlement cases from the old batch close with event `superseded` (status `superseded`). Cases from earlier batches that this period had taken in, held again or sent back return to it with event `rerouted`. Both carry `reason: "lock_reopened"`, the reopen id and the old batch id.
4. Any `payroll_batch.finalized` event for the old batch that hasn't been delivered gets `delivery_status: "superseded"` and is never sent. A worker that claimed the event earlier re-reads it under the send lock before it sends, so it stops; and a send that was in flight when the reopen started made the reopen answer `503` instead. If the send lock's database session is lost during the HTTP call, Cornerstone still fences it: it records the reopen before publishing it, a reopen needs the old batch's event already received and verified, and its receiver answers a repeat of that event from the stored row and refuses any other delivery for the replaced batch.
5. AIRE audits `payroll_batch.superseded` and `payroll_calendar_period.lock_reopened`.

After a reopen, `GET /api/v1/payroll/batches/:id` for the old batch answers `410 Gone` with `status: "superseded"` (never `readiness_status: "finalized"`), and a processing receipt for it answers `409 Conflict` with the same body. Cornerstone must not apply it. Reconciliation and the settlement capture job never open cases on a superseded batch.

Later periods wait for a reopened one (they show `waiting_on_reopen`): while an earlier period is reopened and hasn't locked again, the finalizer leaves later due periods scheduled (`status: "waiting"`) and tries again on the next sweep, so the reopened period can always lock first. A manual admin finalization or recorded processing of a later range is refused the same way (422, "Waiting for the reopened period…"). If the reopened period can't lock at all, later periods stay waiting until an operator resolves it.

At the new cutoff the finalizer creates a new batch with a new public id and `reopen_generation` one higher, and sends a fresh `payroll_batch.finalized` event. `PayrollBatch.live` and `PayrollBatchEntry.effective` leave superseded batches out, so the period's hours are counted once. Database triggers keep this true when code is wrong: a period can return from `finalized` to `scheduled` only with a matching supersession and a later, future cutoff; a superseded batch can't be attached again or receive processing receipts; and a new batch's `reopen_generation` must match the number of superseded batches for those dates (manual batches included). If one of these triggers refuses a finalization, the finalizer answers it as a refusal (422 from the admin endpoint), not a server error. `GET` responses list `lock_reopens` on the period.

Reopening is offered only in Cornerstone Payroll. AIRE has no reopen button.

### Changing the lock time from AIRE

Owners and admins see the next lock on the Payroll page and the dashboard readiness card. `POST /api/v1/payroll_cutoff/lock_time` (`manage_payroll`) validates the request, then calls Cornerstone's `POST /api/v1/integrations/time_payroll/calendar_periods/:external_pay_period_id/cutoff_change` with the shared secret, an `Idempotency-Key`, and the AIRE actor (user ID, name, email, role, linked Cornerstone user if any). AIRE changes only when Cornerstone's republished period arrives. Both apps audit the request. A new time must be at least 15 minutes ahead, and no change is offered once the lock is under 15 minutes away. Until the publication arrives, the card shows the lock AIRE has plus "Waiting for … to arrive from Cornerstone Payroll" (`lock_control.pending_change`). If AIRE refuses that publication, it records `payroll_calendar_period.publication_rejected` and the card says it couldn't apply the change (`state: "rejected"`). If the requested time passes before the publication arrives (30 minutes for Lock now), AIRE could no longer accept it, and the card says it didn't arrive in time (`state: "expired"`). Either way an admin can choose a new time, including the lock AIRE already has. The note disappears once the lock in effect passes. Managers and employees see only the effective cutoff in the existing notices.

### Deploy order

Deploy AIRE first. It accepts old publications (no `cutoff_source`) and new ones. Deploy Cornerstone Payroll second; before that, no override can be published. The same order holds for reopen: if Cornerstone is ahead, an old AIRE refuses the reopen and the batch stands, and Cornerstone shows the refusal.

### Rollback and forward recovery

**Before any reopen has committed in production**, rolling AIRE back to the previous release is safe. Check first with read-only SQL: `SELECT count(*) FROM payroll_batch_supersessions;` must be 0. The previous release runs on the new schema: a batch's `reopen_generation` defaults to 0, which is what the trigger expects while nothing is superseded, the receipt and case triggers do nothing, and `superseded` is only an extra allowed outbox status. Leave the migration in place. Run `20261222100000` down only while the count is still 0, because down drops the supersession table. Roll Cornerstone Payroll back first if both are going back; an older Cornerstone never sends a reopen.

**After a reopen has committed, roll forward only.** The previous AIRE release doesn't know `PayrollBatch.live`: it would treat the superseded batch as still covering its dates, offer it to Cornerstone as finalized, and its overlap check would stop the period from locking again. Fix forward with a new AIRE release instead.

Finishing or stopping an interrupted reopen:

1. **Cornerstone shows the reopen as waiting on time tracking.** AIRE hasn't confirmed it yet, and the old batch stays blocked in Cornerstone. Check AIRE (read-only): `SELECT reopen_id, publication_id, superseded_at FROM payroll_batch_supersessions WHERE reopen_id = '<override id>';`.
   - A row exists: AIRE applied it and the answer was lost. Cornerstone's next retry (or Retry on the pay run) replays the publication, gets 200, and marks it applied.
   - No row, and AIRE answered 503 (busy, or a batch was being sent): the retry continues by itself. Nothing to do unless it keeps failing for more than a few minutes; then check AIRE's logs for the busy reason.
   - No row, and the new lock time has passed: AIRE refuses the retry (422, the cutoff must be in the future), and Cornerstone marks the reopen refused. The old batch stands; pay anything else with Pay late hours.
2. **AIRE reopened the period, but it didn't lock again at the new time.** The period is `scheduled` or `failed` with `last_finalization_error`, and later periods show `status: "waiting"`. Later periods also carry `waiting_on_reopen` (dates and message) in the period contract and the hand-off state, so both cockpits can say why. Fix the cause the error names, then use **Finish locking hours** on the reopened period in Cornerstone Payroll's cockpit (`POST /api/v1/payroll/cockpit/periods/:id/finalize`, `payroll_finalization`, audited with a reason). It retries a `failed` period past its lock time right away, even when no retry is scheduled or it is in backoff (`ScheduledCutoffFinalizer` `force_retry`); the automatic sweep still respects backoff. Payroll order still holds: it locks only if no later batch exists. Lock now can't help here, because AIRE refuses to revise a period once its lock time has passed. If the cause can't be fixed, the period and every later one stay unlocked, so escalate it as a code fix the same day.
3. **There is no undo.** A superseded batch never becomes live again; that is the double-pay guard. The only way forward is a new lock of the period. Finish locking hours is the supported recovery. A "cancel this reopen" action would be a new code change and isn't part of this release.

## Read the calendar

- `GET /api/v1/payroll/calendar_periods` returns up to 100 periods, newest first.
- `GET /api/v1/payroll/calendar_periods/:external_pay_period_id` returns the current period and its retained revision history.

The current record includes `status`, `cutoff_state`, finalization attempts, retry timing, the AIRE batch ID after finalization, and a safe error when attention is required.

## Autonomous cutoff

AIRE checks due periods every minute through its durable production job queue. The finalizer locks the calendar row and the time ledger, then creates one immutable Batch v2 snapshot using the scheduled cutoff instant—even when the worker resumes after an outage.

At cutoff:

- completed `clock` entries, including kiosk, mobile, and legacy clock sources, are eligible without a second approval;
- manual entries and manually corrected entries require explicit approval;
- regular and overtime hours are split using AIRE's configured daily and weekly thresholds, without double-counting hours that cross both thresholds;
- entries created or approved after cutoff, open clocks, pending or denied approvals, and unresolved overtime are retained with a reason;
- missing work categories remain visible in the immutable source batch and block downstream processing until reviewed;
- negative correction rows are retained in the source batch and marked as requiring review before downstream payroll processing; and
- one durable `payroll_batch.finalized` outbox event is created in the same transaction.

Repeating the cutoff worker does not create another batch or event.

The scheduler processes due periods from oldest to newest. If a later batch already exists, AIRE does not automatically backfill an older period: it marks the older calendar period as needing attention without scheduling another automatic retry. This protects the settlement ledger from pulling work or corrections from a later cutoff into an earlier batch.

Every immutable exclusion creates a settlement case in the same transaction. Eligible late or unapproved work is assigned to the next published regular period. If that period is not published yet, the case stays open under the AIRE-admin role with an action due date. An administrator working through Cornerstone can reroute it to a named supplemental run when the payment deadline requires earlier handling.

## AIRE-to-Cornerstone event delivery

AIRE posts pending events to `CORNERSTONE_PAYROLL_EVENTS_URL` with:

- `X-Shared-Secret` for service authentication;
- `Idempotency-Key` equal to the event UUID; and
- a JSON payload containing the calendar identity, schedule version, immutable batch ID, checksum, totals, and issue counts.

Only a `2xx` response marks delivery complete. Configuration, network, and non-`2xx` failures keep the immutable event and retry with bounded exponential backoff. Production requires an HTTPS destination. The receiving Cornerstone endpoint must treat the event UUID idempotently and fetch the authoritative batch through the existing Batch v2 API.

## Production runtime

Production defaults to Solid Queue inside Puma for the current single-server deployment. A dedicated worker may override this later, but at least one scheduler and worker must remain active. The operational health check should alert on:

- a period still unfinalized after cutoff;
- a period with `status: failed`;
- an outbox event whose delivery remains failed; and
- a missing or stopped Solid Queue process.

After five failed attempts by default, AIRE also reports each repeated calendar-finalization or outbox-delivery failure through Rails' production error reporter. Set `PAYROLL_RETRY_ALERT_THRESHOLD` to change that threshold.
