# frozen_string_literal: true

# Companion AIRE side of the two-sided dated period ownership fence (p3.16, #889).
#
# - payroll_period_ownership_fences: singleton (id = 1) installation record.
#   States:
#     * 'fenced'      — AIRE writes for work_date >= native_effective_on (and any
#                       period spanning or starting on/after native_effective_on)
#                       are refused; pre-boundary legacy periods stay open.
#     * 'legacy_open' — Released back to legacy AIRE after verifying Payroll's
#                       signed external_release at a strictly newer generation.
# - payroll_period_ownership_fence_events: append-only evidence and idempotency
#   log of every activation, proof emission, refusal, stale retry, and release.
#
# Database invariants:
# - Singleton id = 1, valid semimonthly boundary day (1st or 16th).
# - activation_generation strictly increases on every update (monotonic).
# - native_effective_on and source_connection_uuid are immutable while fenced.
# - fenced state requires fenced_at, accounted_at, and proof_checksum.
# - legacy_open state requires released_at and release_checksum.
# - Both tables reject DELETE and TRUNCATE; events also reject UPDATE.
module PayrollPeriodOwnershipFenceGuards
  FENCE_TABLE = "payroll_period_ownership_fences"
  EVENT_TABLE = "payroll_period_ownership_fence_events"
  TABLES = [ EVENT_TABLE, FENCE_TABLE ].freeze

  def self.refuse_retained_evidence!(connection, tables = TABLES)
    present = tables.select { |table| connection.table_exists?(table) }
    return if present.empty?

    connection.execute("LOCK TABLE #{present.join(', ')} IN ACCESS EXCLUSIVE MODE")
    retained = present.any? { |table| connection.select_value("SELECT EXISTS (SELECT 1 FROM #{table})") }
    return unless retained

    raise ActiveRecord::IrreversibleMigration,
      "Period ownership fence evidence must be retained. Roll back application code instead."
  end

  def self.schema_sql
    <<~SQL
      CREATE OR REPLACE FUNCTION protect_payroll_period_ownership_fences() RETURNS trigger
      LANGUAGE plpgsql AS $$
      BEGIN
        IF TG_OP IN ('DELETE', 'TRUNCATE') THEN
          RAISE EXCEPTION 'Period ownership fences are retained evidence and cannot be deleted'
            USING ERRCODE = 'check_violation';
        END IF;

        IF (NEW.id, NEW.source_key, NEW.created_at) IS DISTINCT FROM (OLD.id, OLD.source_key, OLD.created_at) THEN
          RAISE EXCEPTION 'Period ownership fence identity is immutable'
            USING ERRCODE = 'check_violation';
        END IF;

        IF NEW.activation_generation <= OLD.activation_generation THEN
          RAISE EXCEPTION 'Period ownership fence generation must strictly increase'
            USING ERRCODE = 'check_violation';
        END IF;

        IF NOT (
          (OLD.state = 'fenced' AND NEW.state IN ('fenced', 'legacy_open')) OR
          (OLD.state = 'legacy_open' AND NEW.state = 'fenced')
        ) THEN
          RAISE EXCEPTION 'Period ownership fence cannot move from % to %', OLD.state, NEW.state
            USING ERRCODE = 'check_violation';
        END IF;

        IF OLD.state = 'fenced' AND NEW.native_effective_on IS DISTINCT FROM OLD.native_effective_on THEN
          RAISE EXCEPTION 'The native effective date is immutable while the fence is active'
            USING ERRCODE = 'check_violation';
        END IF;

        IF OLD.state = 'fenced' AND NEW.source_connection_uuid IS DISTINCT FROM OLD.source_connection_uuid THEN
          RAISE EXCEPTION 'The source connection identity is immutable while the fence is active'
            USING ERRCODE = 'check_violation';
        END IF;

        RETURN NEW;
      END;
      $$;

      DROP TRIGGER IF EXISTS payroll_period_ownership_fences_lifecycle ON payroll_period_ownership_fences;
      CREATE TRIGGER payroll_period_ownership_fences_lifecycle
        BEFORE UPDATE OR DELETE ON payroll_period_ownership_fences
        FOR EACH ROW EXECUTE FUNCTION protect_payroll_period_ownership_fences();

      DROP TRIGGER IF EXISTS payroll_period_ownership_fences_no_truncate ON payroll_period_ownership_fences;
      CREATE TRIGGER payroll_period_ownership_fences_no_truncate
        BEFORE TRUNCATE ON payroll_period_ownership_fences
        FOR EACH STATEMENT EXECUTE FUNCTION protect_payroll_period_ownership_fences();

      CREATE OR REPLACE FUNCTION protect_payroll_period_ownership_fence_events() RETURNS trigger
      LANGUAGE plpgsql AS $$
      BEGIN
        RAISE EXCEPTION 'Period ownership fence events are append-only evidence'
          USING ERRCODE = 'check_violation';
      END;
      $$;

      DROP TRIGGER IF EXISTS payroll_period_ownership_fence_events_append_only ON payroll_period_ownership_fence_events;
      CREATE TRIGGER payroll_period_ownership_fence_events_append_only
        BEFORE UPDATE OR DELETE ON payroll_period_ownership_fence_events
        FOR EACH ROW EXECUTE FUNCTION protect_payroll_period_ownership_fence_events();

      DROP TRIGGER IF EXISTS payroll_period_ownership_fence_events_no_truncate ON payroll_period_ownership_fence_events;
      CREATE TRIGGER payroll_period_ownership_fence_events_no_truncate
        BEFORE TRUNCATE ON payroll_period_ownership_fence_events
        FOR EACH STATEMENT EXECUTE FUNCTION protect_payroll_period_ownership_fence_events();
    SQL
  end
end
