# Dated period ownership fence — AIRE Services (v1)

Companion `aire-services` implementation for Phase 3 slice `p3.16` (GitHub #889), matching Cornerstone Payroll PR #1116 (`docs/TIMEKEEPING_PERIOD_OWNERSHIP_FENCE.md`, contract v1).

## Dark gate and fail-closed enforcement

- Admin handshake endpoints under `/api/v1/admin/payroll_period_ownership_fence` are dark by default and return `404` unless `PAYROLL_PERIOD_OWNERSHIP_FENCE_ENABLED=true`.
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
- If the shared secret is unconfigured, activation and release fail closed with `422 external_proof_unverifiable`.
- Note for future v2: `external_fence_request` (Payroll -> AIRE) is currently operator-mediated and unsigned; a future v2 contract may add HMAC-SHA256 signing on `external_fence_request` if automated activation requests are introduced.

## Generation bounds and operator break-glass / recovery runbook

- **PostgreSQL `int4` cap:** Both activation and release reject `activation_generation > 2_147_483_647` (or `< 1`) with `422` before any database write.
- **Bounded activation step:** `activate` refuses generation jumps greater than `baseline_generation + 5` with `422 generation_jump_too_large` (recording an `activation_refused` event). `baseline_generation` is the maximum of `fence.activation_generation` (`0` when no fence row exists) and the highest `activation_generation` recorded on prior `activate` events (`activation_applied` / `activation_refused`) for the same `source_connection_uuid`, excluding `generation_jump_too_large`, `invalid_fence_request`, `invalid_effective_date`, `source_connection_mismatch`, `effective_date_immutable_while_fenced`, and `stale_fence_generation` refusals. This allows repeated legitimate Payroll abort/retry rounds that hit operational blockers on AIRE (for example `1 -> 3 -> 5 -> 7 -> 9` while unconfigured or `legacy_open`) to advance the `+5` baseline without locking AIRE out, while rejecting manual typos (such as `0 -> 10` or `999`) without advancing the baseline. Strict monotonicity (`activation_generation > fence.activation_generation` once a fence row exists) remains enforced on every transition.
- **Recovery when generations drift (preferred path — no DB intervention):**
  - **When AIRE is `fenced`:**
    1. Inspect AIRE's current `activation_generation`, `state`, and `recent_events` via `GET /api/v1/admin/payroll_period_ownership_fence`.
    2. On Cornerstone Payroll, advance through normal rollback/re-activation attempts until Payroll's generation exceeds AIRE's `activation_generation`.
    3. Deliver Payroll's signed `external_release` (HMAC-verified, not subject to the activation `+5` step cap) to `POST /api/v1/admin/payroll_period_ownership_fence/release` to cleanly reopen AIRE (`legacy_open`), then resume cutover at the next generation.
  - **When AIRE is unconfigured (no fence row) or `legacy_open`:**
    1. `release` is refused in these states (`409 fence_not_configured` or `409 fence_not_active`), so recovery does not use `release`.
    2. In normal multi-attempt cutovers where each Payroll attempt reaches AIRE and is refused for an operational blocker (such as `post_boundary_time_exists`, `external_in_flight_unaccounted`, `boundary_overlaps_pay_period`, or `external_proof_unverifiable`), each refusal advances `baseline_generation` for that `source_connection_uuid`. Resolve the blocker and submit Payroll's next activation request directly.
    3. If Payroll ran multiple abort/retry rounds without calling AIRE so Payroll's generation is more than `5` above AIRE's `baseline_generation` (reported in the `422 generation_jump_too_large` error details), confirm there is no manual typo in `activation_generation`; if Payroll's generation genuinely skipped more than `5` ahead without intermediate AIRE attempts, follow the break-glass procedure below.
- **Break-glass recovery (only if Payroll cannot produce a higher-generation signed release while `fenced`, or an unconfigured/`legacy_open` installation genuinely drifted > 5 generations without intermediate AIRE attempts):**
  1. When `fenced` and the shared secret was lost or rotated out of sync, coordinate a synchronized rotation of `PAYROLL_SHARED_SECRET` on both Cornerstone Payroll and AIRE, then issue and apply a signed `external_release` for the active `source_connection_uuid` and `native_effective_on` at `activation_generation = current + 1`.
  2. Do **not** run `DELETE`/`TRUNCATE` or drop database triggers on `payroll_period_ownership_fences` / `payroll_period_ownership_fence_events`: the lifecycle triggers protect audit evidence and monotonic generation history. Any emergency DBA intervention requires an incident ticket, a full backup of both tables, and a post-incident audit record.

## Locking and database invariants

- Writers must call `require_work_date_writable!`, `require_work_dates_writable!`, `require_period_writable!`, `work_date_fenced?`, or `period_fenced?` inside an open database transaction whenever a lock is requested (`"FOR SHARE"` / `:share` or `"FOR UPDATE"` / `:update`). Calling a locked guard outside a transaction fails closed by raising `Payroll::PeriodOwnershipFence::LockOutsideTransactionError` (subclass of `ArgumentError`). Read-only inspection callers pass `lock: nil`.
- Transitions (`activate` / `release`) acquire `pg_advisory_xact_lock` plus `FOR UPDATE`.
- PostgreSQL constraints and triggers enforce singleton `id = 1`, 1st/16th effective dates, strictly increasing `activation_generation`, immutable `native_effective_on` and `source_connection_uuid` while `fenced`, append-only `payroll_period_ownership_fence_events`, and no `DELETE`/`TRUNCATE` on either table.
- Migration `20261208100000` reverses cleanly while both tables are empty and raises `ActiveRecord::IrreversibleMigration` once any fence or event row exists.
