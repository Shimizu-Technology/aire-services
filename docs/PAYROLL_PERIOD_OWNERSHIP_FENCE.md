# Dated period ownership fence — AIRE Services (v1)

Companion `aire-services` implementation for Phase 3 slice `p3.16` (GitHub #889), matching Cornerstone Payroll PR #1116 (`docs/TIMEKEEPING_PERIOD_OWNERSHIP_FENCE.md`, contract v1).

## Dark gate and fail-closed enforcement

- Admin handshake endpoints under `/api/v1/admin/payroll_period_ownership_fence` are dark by default and return `404` unless `PAYROLL_PERIOD_OWNERSHIP_FENCE_ENABLED` is exactly `true` (case-insensitive, surrounding spaces ignored). Any other value, including `disabled`, `1`, `yes` or `on`, keeps the endpoints dark.
- Access requires `:manage_payroll` (`owner` or `admin`). `manager` and `employee` receive `403` before the feature flag is checked. Every response carries `Cache-Control: private, no-store`.
- When no fence row exists in `payroll_period_ownership_fences`, all existing AIRE routes behave unchanged.
- Once a fence row exists with `state = 'fenced'`, all AIRE writers keep enforcing even if `PAYROLL_PERIOD_OWNERSHIP_FENCE_ENABLED` is later toggled off (fail closed).

## Ownership by Guam work date

| Date / Period | Owner | AIRE behavior when `fenced` |
|---|---|---|
| `work_date < native_effective_on` / `end_date < native_effective_on` | Legacy (AIRE) | Completely open (closing last legacy period, corrections, approvals, overnight clock-out of pre-boundary shifts, receipts, late hours, statements) |
| `work_date >= native_effective_on` / `start_date >= native_effective_on` | Native (Cornerstone Payroll) | Refused (`409 period_owned_by_native_timekeeping`) |
| `start_date < native_effective_on <= end_date` | `boundary_overlap` | Refused (`409 period_owned_by_native_timekeeping`, fail closed) |

## Admin API

| Endpoint | Purpose |
|---|---|
| `GET /api/v1/admin/payroll_period_ownership_fence` | Current singleton fence state, in-flight inventory, `post_boundary_time_entries` count, and last 20 events |
| `GET /api/v1/admin/payroll_period_ownership_fence/inventory` | In-flight counts across all 6 contract categories, local `post_boundary_time_entries` count, and boundary-spanning periods |
| `POST /api/v1/admin/payroll_period_ownership_fence/activate` | Applies Payroll's `external_fence_request`, audits/accounts for all 6 in-flight categories, refuses if any post-boundary `TimeEntry` already exists (`409 post_boundary_time_exists`), fences writes `>= native_effective_on`, and returns signed `external_fence_verification` |
| `POST /api/v1/admin/payroll_period_ownership_fence/release` | Verifies Payroll's signed `external_release` (rejecting stale generations `<= last applied`), and transitions `fenced -> legacy_open` |

## Scope of writer fencing

- **Fenced on/after `native_effective_on`:** Phone and kiosk clock-in, post-boundary clock/break mutations, manual time entry create/edit/delete/approve/deny/undo/corrections, calendar period publication, cutoff lock-time changes, scheduled/manual/cockpit batch finalization, time-summary exports, outbox delivery, cutoff reminders, settlement-case routing into native periods, and **finalized batch CSV export** (`GET /api/v1/admin/payroll_batches/:id/export`). Batch CSV export is intentionally fenced for periods on or after `native_effective_on` because CSV exports feed manual payroll import and must not export native-owned periods; pre-boundary legacy batch CSV exports remain open.
- **Intentionally NOT fenced:** Employee schedules (`schedules`) and leave/PTO requests (`leave_requests`) are workforce-planning records rather than payroll timekeeping inputs and remain open on both sides of `native_effective_on`.
- **Pre-existing post-boundary time entries:** Before fencing, `activate` performs a local check for any `TimeEntry` with `work_date >= native_effective_on` (completed, pending, approved, denied, or open). If any exist, activation refuses with `409 post_boundary_time_exists` (returning up to 25 sample `time_entry_ids` and total count) so finished morning shifts or future manual entries are never orphaned between AIRE and Cornerstone Payroll. This check is local to AIRE and does not alter the 6-category v1 contract `in_flight` hash; operators can inspect `post_boundary_time_entries` on `GET` and `/inventory` ahead of cutover.

## Cryptographic contract (v1)

- `checksum`: lowercase hex `SHA256(JSON.generate(Payroll::CanonicalPayload.canonicalize(payload_without_checksum_and_signature)))` (compact JSON, recursively sorted keys, integer counts preserved as integers).
- `signature`: lowercase hex `HMAC-SHA256(key = PAYROLL_SHARED_SECRET, message = UTF-8 bytes of the 64-character lowercase hex checksum string)`, verified with constant-time comparison (`ActiveSupport::SecurityUtils.secure_compare`).
- **Which secret AIRE uses:** outside staging, AIRE signs and verifies with `PAYROLL_SHARED_SECRET`, and falls back to `TIME_TRACKING_EXPORT_SECRET` only when `PAYROLL_SHARED_SECRET` is absent. On staging only `PAYROLL_SHARED_SECRET` is accepted, and it must pass the staging secret policy. During rotation, the value AIRE resolves (see above) must equal the value Cornerstone Payroll signs with; set `PAYROLL_SHARED_SECRET` explicitly on both sides rather than relying on the fallback.
- If no shared secret resolves, activation and release fail closed with `422 external_proof_unverifiable`.
- **Release timestamps:** a signed `external_release` is refused with `422 external_release_invalid` when `released_at` precedes `native_fenced_at` (the signature binds both values but not their order) or when either is more than 5 minutes in the future.
- Note for future v2: `external_fence_request` (Payroll -> AIRE) is currently operator-mediated and unsigned; a future v2 contract may add HMAC-SHA256 signing on `external_fence_request` if automated activation requests are introduced.

## Generation bounds and operator break-glass / recovery runbook

- **PostgreSQL `int4` cap:** Both activation and release reject `activation_generation > 2_147_483_647` (or `< 1`) with `422` before any change to the **fence row**. The refusal itself is still recorded: an `activation_refused` or `release_refused` event (with a safe fallback generation) and an audit log are written, so even on an unconfigured installation such a request makes the migration irreversible.
- **Bounded activation step:** `activate` refuses generation jumps greater than `baseline_generation + 5` with `422 generation_jump_too_large` (recording an `activation_refused` event). `baseline_generation` is the maximum of `fence.activation_generation` (`0` when no fence row exists) and the highest `activation_generation` recorded on prior `activate` events (`activation_applied` / `activation_refused`) for the same `source_connection_uuid`, excluding `generation_jump_too_large`, `invalid_fence_request`, `invalid_effective_date`, `source_connection_mismatch`, `effective_date_immutable_while_fenced`, and `stale_fence_generation` refusals. This allows repeated legitimate Payroll abort/retry rounds that hit operational blockers on AIRE (for example `1 -> 3 -> 5 -> 7 -> 9` while unconfigured or `legacy_open`) to advance the `+5` baseline without locking AIRE out, while rejecting manual typos (such as `0 -> 10` or `999`) without advancing the baseline. Strict monotonicity (`activation_generation > fence.activation_generation` once a fence row exists) remains enforced on every transition.
- **Recovery when generations drift (preferred path — no DB intervention):**
  - **When AIRE is `fenced`:**
    1. Inspect AIRE's current `activation_generation`, `state`, and `recent_events` via `GET /api/v1/admin/payroll_period_ownership_fence`.
    2. On Cornerstone Payroll, advance through normal rollback/re-activation attempts until Payroll's generation exceeds AIRE's `activation_generation`.
    3. Deliver Payroll's signed `external_release` (HMAC-verified, not subject to the activation `+5` step cap) to `POST /api/v1/admin/payroll_period_ownership_fence/release` to cleanly reopen AIRE (`legacy_open`), then resume cutover at the next generation.
  - **When AIRE is unconfigured (no fence row) or `legacy_open`:**
    1. `release` is refused in these states (`409 fence_not_configured` or `409 fence_not_active`), so recovery does not use `release`.
    2. In normal multi-attempt cutovers where each Payroll attempt reaches AIRE and is refused for an operational blocker (such as `post_boundary_time_exists`, `external_in_flight_unaccounted`, `boundary_overlaps_pay_period`, or `external_proof_unverifiable`), each refusal advances `baseline_generation` for that `source_connection_uuid`. Resolve the blocker and submit Payroll's next activation request directly.
    3. If Payroll ran multiple abort/retry rounds without calling AIRE so Payroll's generation is more than `5` above AIRE's `baseline_generation` (reported in the `422 generation_jump_too_large` error details), confirm there is no manual typo in `activation_generation`. A `generation_jump_too_large` refusal never advances the baseline, so retrying with a new `request_id` fails the same way.
    4. **There is no supported in-band recovery for this state.** AIRE has no endpoint, setting or signed message that lifts the baseline, and the release path is unavailable while unconfigured or `legacy_open`. Do not edit or delete rows. Escalate to engineering with the `GET .../payroll_period_ownership_fence` response and the `422` details. Engineering must ship a reviewed change that preserves the existing events (for example a one-time deploy that raises `MAX_GENERATION_JUMP` for the affected `source_connection_uuid`, or an appended, audited baseline event) and record it in the incident ticket. Until then, AIRE stays unfenced and legacy writers keep working; Payroll must not go live on native timekeeping for dates it cannot fence.
- **Break-glass recovery (only if Payroll cannot produce a higher-generation signed release while `fenced`). It does not recover an unconfigured or `legacy_open` installation that drifted more than `5` generations; use step 4 above for that:**
  1. When `fenced` and the shared secret was lost or rotated out of sync, coordinate a synchronized rotation of `PAYROLL_SHARED_SECRET` on both Cornerstone Payroll and AIRE, then issue and apply a signed `external_release` for the active `source_connection_uuid` and `native_effective_on` at `activation_generation = current + 1`.
  2. Do **not** run `DELETE`/`TRUNCATE` or drop database triggers on `payroll_period_ownership_fences` / `payroll_period_ownership_fence_events`: the lifecycle triggers protect audit evidence and monotonic generation history. Any emergency DBA intervention requires an incident ticket, a full backup of both tables, and a post-incident audit record.

## Activation accounting and local guards

- `pending_finalizers` counts only scheduled-lock periods the finalizer worker can pick up (`PayrollCalendarPeriod.scheduled_locks` in `scheduled` or `failed` status) that end on or after `native_effective_on`. Manual-lock periods never count, and eligible periods count even before their cutoff is due.
- `undelivered_calendar_publications` counts a lock-time request until Cornerstone publishes it, AIRE records its rejection, or its requested time passes. A deferred request (AIRE could not confirm Cornerstone's answer) stays counted after the one-minute duplicate-request guard in `LockControl#request!` lapses.
- **Possible in-flight outbox send:** an outbox claim commits before its HTTP call, so accounting for a pending post-boundary event does not stop a claimed send. Activation refuses with `409 post_boundary_delivery_in_flight` while a pending or failed post-boundary event has a delivery attempt inside the claim window (`OutboxDispatcher::CLAIM_TIMEOUT`, one minute). Retry once it clears. Once fenced, the dispatcher never claims such an event. Pre-boundary deliveries are unaffected. This is a local check and does not change the 6-category v1 `in_flight` hash.
- **Replay:** every event stores a fingerprint of the full submitted operation (the `external_fence_request` or signed `external_release` as received, plus `account_for_in_flight` and `precreated_drafts` for activation). Resubmitting an identical operation with the same `request_id` replays the original result or refusal code. Any change, including a different `fence_nonce` or signed field, returns `409 request_reused`.
- **Late replays:** a replay returns the original event next to the current fence, so after a later transition (for example a release) the response can show a `legacy_open` fence beside an `activation_applied` event. `external_fence_verification` is rebuilt only while that same generation is still fenced, and omitted otherwise.
- **Cutoff-change requests:** `LockControl#request!` checks the fence and writes a durable `payroll_calendar_period.cutoff_change_attempted` audit row in one transaction under the shared fence lock, then calls Cornerstone with no lock held. Until a `cutoff_change_requested` outcome row is recorded after it, activation counts the attempt as an undelivered publication (it covers a request in flight and a process that died mid-call), and it stays counted until a publication or rejection arrives or the requested time passes. A request that starts after activation is refused.
- **Outbox claim window:** activation treats a claim older than `OutboxDispatcher::CLAIM_TIMEOUT` (one minute) as resolved. The dispatcher enforces this: it does not begin the HTTP call once the claim is older than `MAX_CLAIM_AGE_BEFORE_SEND` (`CLAIM_TIMEOUT` minus the 25-second worst-case HTTP time) and returns `claim_expired` instead, so a stalled worker cannot send after the window closes.
- **Automatic settlement routing:** a case opened while closing the last legacy period is routed to the next regular period only if that period is legacy-owned. When the next period is native-owned or spans the boundary, the case stays open and unassigned.
- **Request typing:** `account_for_in_flight` must be a JSON boolean or omitted (`false`); any other value, including a string such as `"disabled"`, is refused with `422 invalid_fence_request`. The replay fingerprint keeps the submitted JSON type, so `false`, `null` and `{}` are different submissions.
- **Unconfirmed cutoff requests:** each deferred or unrecorded request is judged separately, so a newer expired `lock_now` cannot hide an older live `change`. A publication or rejection clears a request only if it carries a schedule version newer than the one the request was made against (recorded in the audit row's `schedule_version`).
- **Replay of the signed proof:** the proof is not stored. A replay re-derives it from the current fence row and the current shared secret, and only while the fence is still fenced at that generation; if the secret was rotated in between, the replayed proof is signed with the new secret.
- **Clock-in availability:** `current_status` reports `can_clock_in: false` with `clock_in_blocked_reason: "period_owned_by_native_timekeeping"` when today's Guam date is native-owned. This is a read-only hint; the authoritative check stays inside the clock-in transaction.
- **Response shape:** `fence`, `event` and `external_fence_verification` in an activate or release response come from that transition's own result. `inventory` and `recent_events` are live reads taken afterwards, and `GET` reads the fence, inventory and events in one `REPEATABLE READ` snapshot.
- `precreated_drafts` must be an integer from `0` to `2_147_483_647` on both the inventory query string and the activation body.

## Locking and database invariants

- Writers must call `require_work_date_writable!`, `require_work_dates_writable!`, `require_period_writable!`, `work_date_fenced?`, or `period_fenced?` inside an open database transaction whenever a lock is requested (`"FOR SHARE"` / `:share` or `"FOR UPDATE"` / `:update`). Calling a locked guard outside a transaction fails closed by raising `Payroll::PeriodOwnershipFence::LockOutsideTransactionError` (subclass of `ArgumentError`). Read-only inspection callers pass `lock: nil`.
- Transitions (`activate` / `release`) acquire `pg_advisory_xact_lock` plus `FOR UPDATE`.
- PostgreSQL constraints and triggers enforce singleton `id = 1`, finite 1st/16th effective dates, a nonblank `refusal_code` on refused events (and none on applied events), strictly increasing `activation_generation`, immutable `native_effective_on` and `source_connection_uuid` while `fenced`, append-only `payroll_period_ownership_fence_events`, and no `DELETE`/`TRUNCATE` on either table.
- Migration `20261208100000` reverses cleanly while both tables are empty and raises `ActiveRecord::IrreversibleMigration` once any fence or event row exists.
