# frozen_string_literal: true

# Lock reopen: Cornerstone Payroll can reopen a period AIRE already locked,
# before any of its hours were imported or paid. The finalized batch is kept
# untouched; an append-only supersession row marks it replaced, and the
# period returns to scheduled with the new cutoff. The period guard allows
# exactly that transition, and nothing ever re-attaches a superseded batch.
class CreatePayrollBatchSupersessions < ActiveRecord::Migration[8.1]
  PROTECTED_COLUMNS = %w[
    external_pay_period_id start_date end_date pay_date time_zone cutoff_days_before
    schema_version cutoff_rule cutoff_days previous_regular_pay_date lock_mode cutoff_enforcement_starts_on
  ].freeze

  def up
    execute "SET LOCAL lock_timeout = '5s'"

    create_table :payroll_batch_supersessions do |t|
      t.references :payroll_batch, null: false, foreign_key: true, index: { unique: true }
      t.references :payroll_calendar_period, null: false, foreign_key: true
      t.uuid :reopen_id, null: false
      t.uuid :publication_id, null: false
      t.integer :schedule_version, null: false
      t.text :reason, null: false
      t.jsonb :set_by, null: false
      t.datetime :previous_cutoff_at, null: false
      t.datetime :new_cutoff_at, null: false
      t.datetime :superseded_at, null: false
      t.datetime :created_at, null: false

      t.index :reopen_id, unique: true
      t.index :publication_id, unique: true
      t.check_constraint "length(btrim(reason)) > 0 AND length(reason) <= 500", name: "check_payroll_batch_supersession_reason"
      t.check_constraint "jsonb_typeof(set_by) = 'object' AND length(btrim(COALESCE(set_by->>'name', ''))) > 0",
                         name: "check_payroll_batch_supersession_actor"
      t.check_constraint "new_cutoff_at > previous_cutoff_at", name: "check_payroll_batch_supersession_cutoff"
    end

    execute <<~SQL
      CREATE TRIGGER payroll_batch_supersessions_append_only BEFORE DELETE OR UPDATE ON public.payroll_batch_supersessions
        FOR EACH ROW EXECUTE FUNCTION public.protect_finalized_payroll_records();
      CREATE TRIGGER payroll_batch_supersessions_prevent_truncate BEFORE TRUNCATE ON public.payroll_batch_supersessions
        FOR EACH STATEMENT EXECUTE FUNCTION public.protect_finalized_payroll_records();
    SQL

    # A reopened period's next batch shares its dates with the superseded one.
    # The generation keeps one live regular batch per dates: it must equal the
    # number of superseded regular batches for those dates when inserted.
    add_column :payroll_batches, :reopen_generation, :integer, null: false, default: 0
    remove_index :payroll_batches, name: "index_payroll_batches_on_start_date_and_end_date"
    add_index :payroll_batches, %i[start_date end_date reopen_generation], unique: true,
              where: "COALESCE(payload->>'purpose', 'regular') = 'regular'",
              name: "index_payroll_batches_on_dates_and_reopen_generation"
    execute <<~SQL
      CREATE FUNCTION public.require_payroll_batch_reopen_generation() RETURNS trigger
          LANGUAGE plpgsql
          AS $$
      BEGIN
        IF COALESCE(NEW.payload->>'purpose', 'regular') = 'regular' AND NEW.reopen_generation <> (
          SELECT count(*) FROM payroll_batches b
          JOIN payroll_batch_supersessions s ON s.payroll_batch_id = b.id
          WHERE b.start_date = NEW.start_date AND b.end_date = NEW.end_date
            AND COALESCE(b.payload->>'purpose', 'regular') = 'regular'
        ) THEN
          RAISE EXCEPTION 'a regular payroll batch must follow every superseded batch for its dates';
        END IF;
        RETURN NEW;
      END;
      $$;
      CREATE TRIGGER payroll_batches_reopen_generation BEFORE INSERT ON public.payroll_batches
        FOR EACH ROW EXECUTE FUNCTION public.require_payroll_batch_reopen_generation();
    SQL

    # A receipt for a superseded batch would claim hours it no longer holds.
    # FOR SHARE waits for a reopen holding the batch row, then sees its row.
    execute <<~SQL
      CREATE FUNCTION public.refuse_superseded_payroll_batch_receipt() RETURNS trigger
          LANGUAGE plpgsql
          AS $$
      BEGIN
        PERFORM 1 FROM payroll_batches WHERE id = NEW.payroll_batch_id FOR SHARE;
        IF EXISTS (SELECT 1 FROM payroll_batch_supersessions s WHERE s.payroll_batch_id = NEW.payroll_batch_id) THEN
          RAISE EXCEPTION 'payroll batch % was superseded by a lock reopen', NEW.payroll_batch_id;
        END IF;
        RETURN NEW;
      END;
      $$;
      CREATE TRIGGER payroll_batch_processing_events_live_batch BEFORE INSERT ON public.payroll_batch_processing_events
        FOR EACH ROW EXECUTE FUNCTION public.refuse_superseded_payroll_batch_receipt();
      CREATE TRIGGER payroll_entry_processing_events_live_batch BEFORE INSERT ON public.payroll_entry_processing_events
        FOR EACH ROW EXECUTE FUNCTION public.refuse_superseded_payroll_batch_receipt();
    SQL

    # At most two reopens per period, even if application code is wrong.
    execute <<~SQL
      CREATE FUNCTION public.limit_payroll_batch_supersessions_per_period() RETURNS trigger
          LANGUAGE plpgsql
          AS $$
      BEGIN
        PERFORM 1 FROM payroll_calendar_periods WHERE id = NEW.payroll_calendar_period_id FOR UPDATE;
        IF (SELECT count(*) FROM payroll_batch_supersessions s WHERE s.payroll_calendar_period_id = NEW.payroll_calendar_period_id) >= 2 THEN
          RAISE EXCEPTION 'payroll calendar period % was already reopened twice', NEW.payroll_calendar_period_id;
        END IF;
        RETURN NEW;
      END;
      $$;
      CREATE TRIGGER payroll_batch_supersessions_limit BEFORE INSERT ON public.payroll_batch_supersessions
        FOR EACH ROW EXECUTE FUNCTION public.limit_payroll_batch_supersessions_per_period();
    SQL

    # Settlement cases opened by reconciliation or the capture job must not
    # attach to a batch a reopen replaced. The coordinator checks first; this
    # backs it up for any other path.
    execute <<~SQL
      CREATE FUNCTION public.refuse_superseded_settlement_case_origin() RETURNS trigger
          LANGUAGE plpgsql
          AS $$
      BEGIN
        PERFORM 1 FROM payroll_batches WHERE id = NEW.origin_payroll_batch_id FOR SHARE;
        IF EXISTS (SELECT 1 FROM payroll_batch_supersessions s WHERE s.payroll_batch_id = NEW.origin_payroll_batch_id) THEN
          RAISE EXCEPTION 'payroll batch % was superseded by a lock reopen', NEW.origin_payroll_batch_id;
        END IF;
        RETURN NEW;
      END;
      $$;
      CREATE TRIGGER payroll_settlement_cases_live_origin BEFORE INSERT ON public.payroll_settlement_cases
        FOR EACH ROW EXECUTE FUNCTION public.refuse_superseded_settlement_case_origin();
    SQL

    # A finalized event for a replaced batch is never sent again.
    remove_check_constraint :payroll_outbox_events, name: "check_payroll_outbox_delivery_status"
    add_check_constraint :payroll_outbox_events, "delivery_status IN ('pending', 'failed', 'delivered', 'superseded')",
                         name: "check_payroll_outbox_delivery_status"

    unchanged = PROTECTED_COLUMNS.map { |column| "NEW.#{column} IS NOT DISTINCT FROM OLD.#{column}" }.join("\n           AND ")
    execute <<~SQL
      CREATE OR REPLACE FUNCTION public.protect_payroll_calendar_period_after_cutoff() RETURNS trigger
          LANGUAGE plpgsql
          AS $$
      BEGIN
        IF TG_OP = 'DELETE' THEN
          RAISE EXCEPTION 'payroll calendar periods cannot be deleted';
        END IF;

        -- A superseded batch never becomes a period's batch again.
        IF NEW.payroll_batch_id IS NOT NULL
           AND NEW.payroll_batch_id IS DISTINCT FROM OLD.payroll_batch_id
           AND EXISTS (SELECT 1 FROM payroll_batch_supersessions s WHERE s.payroll_batch_id = NEW.payroll_batch_id) THEN
          RAISE EXCEPTION 'a superseded payroll batch cannot be attached to a period';
        END IF;

        IF OLD.status = 'finalized' THEN
          -- The only way out of finalized: an audited lock reopen that
          -- supersedes this period's batch in the same transaction, keeps the
          -- period's identity and dates, and sets a later, future cutoff.
          IF NEW.status = 'scheduled'
             AND NEW.payroll_batch_id IS NULL
             AND NEW.finalized_at IS NULL
             AND OLD.payroll_batch_id IS NOT NULL
             AND NEW.schedule_version > OLD.schedule_version
             AND NEW.cutoff_at > (CURRENT_TIMESTAMP AT TIME ZONE 'UTC')
             AND #{unchanged}
             AND EXISTS (
               SELECT 1 FROM payroll_batch_supersessions s
               WHERE s.payroll_batch_id = OLD.payroll_batch_id
                 AND s.payroll_calendar_period_id = OLD.id
                 AND s.publication_id = NEW.publication_id
                 AND s.new_cutoff_at = NEW.cutoff_at
             ) THEN
            RETURN NEW;
          END IF;
          RAISE EXCEPTION 'finalized payroll calendar periods are immutable';
        END IF;

        IF (CURRENT_TIMESTAMP AT TIME ZONE 'UTC') >= OLD.cutoff_at
           AND (
             NEW.external_pay_period_id IS DISTINCT FROM OLD.external_pay_period_id
             OR NEW.start_date IS DISTINCT FROM OLD.start_date
             OR NEW.end_date IS DISTINCT FROM OLD.end_date
             OR NEW.pay_date IS DISTINCT FROM OLD.pay_date
             OR NEW.cutoff_at IS DISTINCT FROM OLD.cutoff_at
             OR NEW.time_zone IS DISTINCT FROM OLD.time_zone
             OR NEW.cutoff_days_before IS DISTINCT FROM OLD.cutoff_days_before
             OR NEW.schema_version IS DISTINCT FROM OLD.schema_version
             OR NEW.cutoff_rule IS DISTINCT FROM OLD.cutoff_rule
             OR NEW.cutoff_days IS DISTINCT FROM OLD.cutoff_days
             OR NEW.previous_regular_pay_date IS DISTINCT FROM OLD.previous_regular_pay_date
             OR NEW.schedule_version IS DISTINCT FROM OLD.schedule_version
             OR NEW.publication_id IS DISTINCT FROM OLD.publication_id
             OR NEW.request_checksum IS DISTINCT FROM OLD.request_checksum
             OR NEW.cutoff_source IS DISTINCT FROM OLD.cutoff_source
             OR NEW.policy_cutoff_at IS DISTINCT FROM OLD.policy_cutoff_at
             OR NEW.cutoff_override IS DISTINCT FROM OLD.cutoff_override
           ) THEN
          RAISE EXCEPTION 'payroll calendar schedules cannot change after cutoff';
        END IF;

        RETURN NEW;
      END;
      $$;
    SQL
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    if select_value("SELECT EXISTS (SELECT 1 FROM payroll_batch_supersessions)")
      raise ActiveRecord::IrreversibleMigration, "Payroll batch supersessions exist; they are payroll evidence and cannot be dropped"
    end

    execute <<~SQL
      CREATE OR REPLACE FUNCTION public.protect_payroll_calendar_period_after_cutoff() RETURNS trigger
          LANGUAGE plpgsql
          AS $$
      BEGIN
        IF TG_OP = 'DELETE' THEN
          RAISE EXCEPTION 'payroll calendar periods cannot be deleted';
        END IF;

        IF OLD.status = 'finalized' THEN
          RAISE EXCEPTION 'finalized payroll calendar periods are immutable';
        END IF;

        IF (CURRENT_TIMESTAMP AT TIME ZONE 'UTC') >= OLD.cutoff_at
           AND (
             NEW.external_pay_period_id IS DISTINCT FROM OLD.external_pay_period_id
             OR NEW.start_date IS DISTINCT FROM OLD.start_date
             OR NEW.end_date IS DISTINCT FROM OLD.end_date
             OR NEW.pay_date IS DISTINCT FROM OLD.pay_date
             OR NEW.cutoff_at IS DISTINCT FROM OLD.cutoff_at
             OR NEW.time_zone IS DISTINCT FROM OLD.time_zone
             OR NEW.cutoff_days_before IS DISTINCT FROM OLD.cutoff_days_before
             OR NEW.schema_version IS DISTINCT FROM OLD.schema_version
             OR NEW.cutoff_rule IS DISTINCT FROM OLD.cutoff_rule
             OR NEW.cutoff_days IS DISTINCT FROM OLD.cutoff_days
             OR NEW.previous_regular_pay_date IS DISTINCT FROM OLD.previous_regular_pay_date
             OR NEW.schedule_version IS DISTINCT FROM OLD.schedule_version
             OR NEW.publication_id IS DISTINCT FROM OLD.publication_id
             OR NEW.request_checksum IS DISTINCT FROM OLD.request_checksum
             OR NEW.cutoff_source IS DISTINCT FROM OLD.cutoff_source
             OR NEW.policy_cutoff_at IS DISTINCT FROM OLD.policy_cutoff_at
             OR NEW.cutoff_override IS DISTINCT FROM OLD.cutoff_override
           ) THEN
          RAISE EXCEPTION 'payroll calendar schedules cannot change after cutoff';
        END IF;

        RETURN NEW;
      END;
      $$;
    SQL
    execute "DROP TRIGGER IF EXISTS payroll_batches_reopen_generation ON public.payroll_batches"
    execute "DROP FUNCTION IF EXISTS public.require_payroll_batch_reopen_generation()"
    remove_index :payroll_batches, name: "index_payroll_batches_on_dates_and_reopen_generation"
    add_index :payroll_batches, %i[start_date end_date], unique: true,
              where: "COALESCE(payload->>'purpose', 'regular') = 'regular'",
              name: "index_payroll_batches_on_start_date_and_end_date"
    remove_column :payroll_batches, :reopen_generation
    execute "DROP TRIGGER IF EXISTS payroll_entry_processing_events_live_batch ON public.payroll_entry_processing_events"
    execute "DROP TRIGGER IF EXISTS payroll_batch_processing_events_live_batch ON public.payroll_batch_processing_events"
    execute "DROP FUNCTION IF EXISTS public.refuse_superseded_payroll_batch_receipt()"
    execute "DROP TRIGGER IF EXISTS payroll_batch_supersessions_limit ON public.payroll_batch_supersessions"
    execute "DROP FUNCTION IF EXISTS public.limit_payroll_batch_supersessions_per_period()"
    execute "DROP TRIGGER IF EXISTS payroll_settlement_cases_live_origin ON public.payroll_settlement_cases"
    execute "DROP FUNCTION IF EXISTS public.refuse_superseded_settlement_case_origin()"
    remove_check_constraint :payroll_outbox_events, name: "check_payroll_outbox_delivery_status"
    add_check_constraint :payroll_outbox_events, "delivery_status IN ('pending', 'failed', 'delivered')",
                         name: "check_payroll_outbox_delivery_status"
    execute "DROP TRIGGER IF EXISTS payroll_batch_supersessions_prevent_truncate ON public.payroll_batch_supersessions"
    execute "DROP TRIGGER IF EXISTS payroll_batch_supersessions_append_only ON public.payroll_batch_supersessions"
    drop_table :payroll_batch_supersessions
  end
end
