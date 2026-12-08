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
| `GET /api/v1/admin/payroll_period_ownership_fence` | Current singleton fence state, in-flight inventory, and last 20 events |
| `GET /api/v1/admin/payroll_period_ownership_fence/inventory` | In-flight counts across all 6 contract categories and boundary-spanning periods |
| `POST /api/v1/admin/payroll_period_ownership_fence/activate` | Applies Payroll's `external_fence_request`, audits/accounts for all 6 in-flight categories, fences writes `>= native_effective_on`, and returns signed `external_fence_verification` |
| `POST /api/v1/admin/payroll_period_ownership_fence/release` | Verifies Payroll's signed `external_release` (rejecting stale generations `<= last applied`), and transitions `fenced -> legacy_open` |

## Cryptographic contract (v1)

- `checksum`: lowercase hex `SHA256(JSON.generate(Payroll::CanonicalPayload.canonicalize(payload_without_checksum_and_signature)))` (compact JSON, recursively sorted keys, integer counts preserved as integers).
- `signature`: lowercase hex `HMAC-SHA256(key = PAYROLL_SHARED_SECRET, message = UTF-8 bytes of the 64-character lowercase hex checksum string)`, verified with constant-time comparison (`ActiveSupport::SecurityUtils.secure_compare`).
- If the shared secret is unconfigured, activation and release fail closed with `422 external_proof_unverifiable`.

## Locking and database invariants

- Writers acquire `pg_advisory_xact_lock_shared` plus the singleton `payroll_period_ownership_fences` row `FOR SHARE` inside their write transaction.
- Transitions (`activate` / `release`) acquire `pg_advisory_xact_lock` plus `FOR UPDATE`.
- PostgreSQL constraints and triggers enforce singleton `id = 1`, 1st/16th effective dates, strictly increasing `activation_generation`, immutable `native_effective_on` and `source_connection_uuid` while `fenced`, append-only `payroll_period_ownership_fence_events`, and no `DELETE`/`TRUNCATE` on either table.
- Migration `20261208100000` reverses cleanly while both tables are empty and raises `ActiveRecord::IrreversibleMigration` once any fence or event row exists.
