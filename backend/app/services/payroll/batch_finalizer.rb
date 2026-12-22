# frozen_string_literal: true

module Payroll
  class BatchFinalizer
    ADVISORY_LOCK_KEY = 638_318_281
    LOCK_TIMEOUT = "5s"

    class FinalizationError < StandardError; end
    class ExistingBatchError < FinalizationError; end
    class PublishedCalendarError < FinalizationError; end
    class OutOfOrderFinalizationError < FinalizationError; end
    # An earlier period was reopened and hasn't locked again. Not a failure: the
    # scheduled finalizer leaves this period scheduled and tries again later.
    class ReopenedPeriodPendingError < FinalizationError; end
    # Messages raised by the lock reopen triggers (20261222100000).
    DATABASE_REFUSALS = [
      "a regular payroll batch must follow every superseded batch for its dates",
      "a superseded payroll batch cannot be attached to a period",
      "was superseded by a lock reopen"
    ].freeze

    attr_reader :start_date, :end_date, :actor, :acknowledge_negative_adjustments, :negative_adjustment_note,
                :manual_processing, :cutoff_at, :processed_at, :external_pay_period_id, :processing_note,
                :acknowledge_missing_categories, :automated_cutoff, :calendar_period, :manual_calendar_lock

    def initialize(start_date:, end_date:, actor:, acknowledge_negative_adjustments: false, negative_adjustment_note: nil,
                   manual_processing: false, cutoff_at: nil, processed_at: nil, external_pay_period_id: nil,
                   processing_note: nil, acknowledge_missing_categories: false, automated_cutoff: false,
                   calendar_period: nil, manual_calendar_lock: false, calendar_authorization: nil, calendar_lock_reason: nil, manual_batch_reference: nil, excluded_source_entry_ids: nil)
      @start_date = parse_date!(start_date, "start_date")
      @end_date = parse_date!(end_date, "end_date")
      @actor = actor
      @acknowledge_negative_adjustments = ActiveModel::Type::Boolean.new.cast(acknowledge_negative_adjustments)
      @negative_adjustment_note = negative_adjustment_note.to_s.strip
      @manual_processing = ActiveModel::Type::Boolean.new.cast(manual_processing)
      @automated_cutoff = ActiveModel::Type::Boolean.new.cast(automated_cutoff)
      @calendar_period = calendar_period
      @manual_calendar_lock = manual_calendar_lock
      @calendar_lock_reason = calendar_lock_reason.to_s.strip
      @calendar_authorization = calendar_authorization
      @cutoff_at = if @manual_processing
        parse_manual_time!(cutoff_at, "cutoff_at")
      elsif cutoff_at.present?
        parse_time!(cutoff_at, "cutoff_at")
      end
      @processed_at = parse_manual_time!(processed_at, "processed_at") if @manual_processing
      @external_pay_period_id = external_pay_period_id.to_s.strip
      @processing_note = processing_note.to_s.strip
      @excluded_source_entry_ids = excluded_source_entry_ids if @manual_processing
      @manual_batch_reference = manual_batch_reference if @manual_processing
      @acknowledge_missing_categories = ActiveModel::Type::Boolean.new.cast(acknowledge_missing_categories)
      raise ArgumentError, "end_date must be on or after start_date" if @end_date < @start_date
      if (@end_date - @start_date).to_i > BatchBuilder::MAX_RANGE_DAYS
        raise ArgumentError, "date range may not exceed #{BatchBuilder::MAX_RANGE_DAYS} days"
      end
      validate_manual_processing_input! if @manual_processing
      validate_automated_cutoff_input! if @automated_cutoff
    end

    def call
      ConnectedPayrollMode.require_enabled! if calendar_period
      source_ledger_locked_at = nil
      outcome = "failed"
      batch = PayrollBatch.transaction do
        configure_lock_timeout!
        lock_publication_for_manual_finalization!
        lock_finalization!
        PeriodOwnershipFence.require_period_writable!(start_date: start_date, end_date: end_date)
        validate_calendar_authority!
        reject_published_calendar! unless authorized_calendar?
        lock_source_ledger!
        source_ledger_locked_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        cutoff = if manual_calendar_lock
          ActiveRecord::Base.connection.select_value("SELECT clock_timestamp()").utc
        else
          cutoff_at || Time.current
        end
        reference = build_reference(cutoff)
        reject_out_of_order_automated_batch!
        reject_overlapping_batch!
        LegacyPaidHistoryGuard.check! unless manual_processing || calendar_period
        reject_out_of_order_manual_processing! if manual_processing
        SettlementCaseCoordinator.prepare_for_period!(calendar_period) if calendar_period
        result = BatchBuilder.new(
          start_date: start_date,
          end_date: end_date,
          cutoff_at: cutoff,
          batch_reference: reference,
          calendar_period: calendar_period,
          manual_processing: manual_processing,
          excluded_source_entry_ids: @excluded_source_entry_ids
        ).call
        validate_result!(result)
        validate_manual_snapshot!(result) if manual_processing
        payload = finalized_payload(result.fetch(:payload))
        checksum = CanonicalPayload.checksum(payload)
        batch = PayrollBatch.create!(
          public_id: reference,
          reopen_generation: reopen_generation,
          allocation_contract_version: result.fetch(:payload)[:allocation_contract_version],
          start_date: result.fetch(:start_date),
          end_date: result.fetch(:end_date),
          cutoff_at: cutoff,
          finalized_at: automated_cutoff ? Time.current : cutoff,
          finalized_by: actor,
          checksum: checksum,
          payload: payload,
          summary: result.fetch(:summary),
          issues: result.fetch(:issues)
        )
        result.fetch(:rows).each { |row| batch.payroll_batch_entries.create!(row) }
        result.fetch(:exclusions).each do |row|
          batch.payroll_batch_exclusions.create!(row.except(:work_date))
        end
        calendar_period.payroll_batch = batch if calendar_period
        SettlementCaseCoordinator.finalize_period!(period: calendar_period, batch: batch, actor: actor) if calendar_period
        record_manual_processing!(batch) if manual_processing
        AuditLog.record!(
          action: "payroll_batch.finalized",
          actor: actor,
          actor_kind: actor ? "user" : "system",
          source: actor ? "admin" : "system",
          auditable: batch,
          event_category: "payroll",
          metadata: {
            start_date: batch.start_date.iso8601,
            end_date: batch.end_date.iso8601,
            cutoff_at: batch.cutoff_at.iso8601,
            checksum: batch.checksum,
            summary: batch.summary,
            issues: batch.issues,
            negative_adjustment_note: negative_adjustment_note.presence,
            manual_processing: manual_processing,
            automated_cutoff: automated_cutoff,
            manual_calendar_lock: manual_calendar_lock,
            calendar_lock_reason: @calendar_lock_reason.presence,
            processing_note: processing_note.presence,
            external_pay_period_id: external_pay_period_id.presence,
            processed_at: processed_at&.iso8601
          }.compact
        )
        batch
      end
      outcome = "succeeded"
      batch
    rescue ActiveRecord::LockWaitTimeout
      raise FinalizationError, "Time tracking is busy. Wait a moment and finalize this payroll batch again."
    rescue ActiveRecord::RecordNotUnique
      raise ExistingBatchError, "A payroll batch already covers these dates. Refresh and try again."
    rescue ActiveRecord::StatementInvalid => e
      # The database's reopen guards back up the checks above; answer them as a
      # refusal, not a server error.
      raise unless DATABASE_REFUSALS.any? { |message| e.message.include?(message) }

      raise FinalizationError, "These dates changed while this batch was being finalized. Refresh and try again."
    ensure
      record_source_ledger_blocking_window(source_ledger_locked_at, outcome) if source_ledger_locked_at
    end

    private

    def parse_date!(value, name)
      raise ArgumentError, "#{name} is required" if value.blank?

      Date.iso8601(value.to_s)
    rescue Date::Error
      raise ArgumentError, "#{name} must be a valid ISO 8601 date (YYYY-MM-DD)"
    end

    def parse_manual_time!(value, name)
      raise ArgumentError, "#{name} is required when recording manually processed payroll" if value.blank?

      parse_time!(value, name)
    end

    def parse_time!(value, name)
      begin
        Time.iso8601(value.to_s)
      rescue ArgumentError
        raise ArgumentError, "#{name} must be a valid ISO 8601 timestamp"
      end
    end

    def validate_automated_cutoff_input!
      raise ArgumentError, "automated cutoff cannot be combined with manual processing" if manual_processing
      raise ArgumentError, "cutoff_at is required for an automated cutoff" if cutoff_at.blank?
      raise ArgumentError, "cutoff_at cannot be in the future" if cutoff_at > Time.current
    end

    def validate_manual_processing_input!
      raise ArgumentError, "cutoff_at cannot be in the future" if cutoff_at > Time.current
      raise ArgumentError, "processed_at cannot be before cutoff_at" if processed_at < cutoff_at
      raise ArgumentError, "processed_at cannot be in the future" if processed_at > Time.current
      raise ArgumentError, "Cornerstone pay period ID is required" if external_pay_period_id.blank?
      raise ArgumentError, "Processing note must be at least 10 characters" if processing_note.length < 10
    end

    def configure_lock_timeout!
      quoted_timeout = ActiveRecord::Base.connection.quote(LOCK_TIMEOUT)
      ActiveRecord::Base.connection.execute("SET LOCAL lock_timeout = #{quoted_timeout}")
    end

    # Publication owns its advisory lock before taking period rows. Scheduled
    # finalization already owns a period row before the batch lock, so it must
    # never request this publication lock. Unlinked manual batches take both
    # advisories in publication -> batch order and do not lock calendar rows.
    def lock_publication_for_manual_finalization!
      return if authorized_calendar?

      ActiveRecord::Base.connection.execute("SELECT pg_advisory_xact_lock(#{CalendarPeriodPublisher::ADVISORY_LOCK_KEY})")
    end

    def authorized_calendar?
      calendar_period && @calendar_authorization.equal?(ScheduledCutoffFinalizer.const_get(:BATCH_AUTHORIZATION, false))
    end

    def validate_calendar_authority!
      if manual_calendar_lock && !calendar_period
        raise PublishedCalendarError, "Manual calendar lock requires an authorized published calendar"
      end
      if calendar_period && !authorized_calendar?
        raise PublishedCalendarError, "Published calendars must use their cockpit Lock or scheduled finalizer"
      end
      return unless authorized_calendar?

      valid = calendar_period.persisted? && calendar_period.status != "finalized" &&
        calendar_period.start_date == start_date && calendar_period.end_date == end_date && !manual_processing
      valid &&= if calendar_period.manual_lock?
        manual_calendar_lock && !automated_cutoff && actor.is_a?(User) && actor.persisted? &&
          @calendar_lock_reason.present? && cutoff_at.nil?
      else
        automated_cutoff && !manual_calendar_lock && cutoff_at == calendar_period.cutoff_at && cutoff_at <= Time.current
      end
      raise PublishedCalendarError, "Calendar lock mode, range or cutoff does not authorize this finalization" unless valid
    end

    def reject_published_calendar!
      period = PayrollCalendarPeriod.overlapping(start_date, end_date).order(:start_date, :id).first
      return unless period

      raise PublishedCalendarError,
            "This range overlaps published payroll calendar #{period.external_pay_period_id}. Use its Lock action in Cornerstone Payroll or view its finalized batch."
    end

    def lock_finalization!
      ActiveRecord::Base.connection.execute("SELECT pg_advisory_xact_lock(#{ADVISORY_LOCK_KEY})")
    end

    # A finalized batch must represent one coherent instant. The short-lived
    # SHARE locks let in-flight ledger writes finish, then prevent new time or
    # break writes until the immutable snapshot and audit event are committed.
    # User/category labels remain readable without blocking their writers; the
    # category IDs are already snapshotted on TimeEntry.
    def lock_source_ledger!
      tables = %w[time_entries time_entry_breaks]
      tables << "payroll_time_entry_revisions" if ActiveRecord::Base.connection.data_source_exists?("payroll_time_entry_revisions")
      ActiveRecord::Base.connection.execute("LOCK TABLE #{tables.join(', ')} IN SHARE MODE")
    end

    def record_source_ledger_blocking_window(started_at, outcome)
      duration_ms = ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - started_at) * 1000).round(1)
      details = {
        event: "payroll.source_ledger_blocking",
        outcome: outcome,
        duration_ms: duration_ms,
        start_date: start_date.to_s,
        end_date: end_date.to_s
      }
      best_effort { ActiveSupport::Notifications.instrument("payroll.source_ledger_blocking", details) }
      best_effort { Rails.logger.info(details.to_json) }
    end

    # Observability runs after the database transaction has committed. A broken
    # subscriber or log sink must never turn a successful finalization into an
    # apparent failure that an operator might retry.
    def best_effort
      yield
    rescue StandardError
      nil
    end

    def reject_overlapping_batch!
      overlap = PayrollBatch.regular.where("start_date <= ? AND end_date >= ?", end_date, start_date).first
      return unless overlap

      raise ExistingBatchError, "Payroll batch #{overlap.public_id} already covers part of this period"
    end

    def reject_out_of_order_automated_batch!
      # Every kind of finalization waits: a later batch, automatic or manual,
      # would leave the reopened period unable to lock again.
      # Read under the batch lock, which Payroll::LockReopen also holds, so a
      # reopen that committed first is always seen here.
      reopened = PayrollCalendarPeriod.where(status: %w[scheduled failed]).where("end_date < ?", start_date)
        .where(id: PayrollBatchSupersession.select(:payroll_calendar_period_id)).order(:start_date).first
      if reopened
        raise ReopenedPeriodPendingError,
              "Waiting for the reopened period #{reopened.start_date.iso8601} to #{reopened.end_date.iso8601} to lock again"
      end
      return unless automated_cutoff

      # Payroll order is the work period, not the snapshot instant: an earlier
      # manual calendar may legitimately be locked after this scheduled cutoff.
      later_batch = PayrollBatch.regular.where("start_date > ?", end_date).order(:start_date, :id).first
      return unless later_batch

      raise OutOfOrderFinalizationError,
            "A later payroll batch (#{later_batch.public_id}) is already finalized. Review this older period before retrying."
    end

    def reject_out_of_order_manual_processing!
      later = PayrollBatch.regular.where("end_date >= ? OR cutoff_at > ?", start_date, cutoff_at).first
      return unless later

      raise OutOfOrderFinalizationError, "Record already processed periods in work-date and cutoff order; review #{later.public_id} first"
    end

    def validate_manual_snapshot!(result)
      unless result.fetch(:rows).all? { |row| row.fetch(:work_date).between?(start_date, end_date) }
        raise FinalizationError, "Record already processed cannot include work outside the selected range; reconcile this entry's split periods separately"
      end
      ids = result.fetch(:rows).map { |row| row.fetch(:source_time_entry_id) }
      return unless TimeEntry.where(id: ids).where("updated_at > ?", cutoff_at).exists?

      raise FinalizationError, "Entries changed after the paid snapshot. Report already paid pending evidence and reconcile exact paycheck hours before recording this range; current hours cannot reconstruct historical payment."
    end

    def validate_result!(result)
      issues = result.fetch(:issues)
      if issues.fetch(:missing_category_count).positive?
        unless manual_processing && acknowledge_missing_categories
          raise FinalizationError, "Resolve missing work categories before finalizing this payroll batch" unless automated_cutoff
        end
      end
      return unless issues.fetch(:negative_adjustment_count).positive?
      return if automated_cutoff || manual_calendar_lock
      return if acknowledge_negative_adjustments && negative_adjustment_note.present?

      raise FinalizationError, "Negative payroll corrections require acknowledgement and an explanatory note"
    end

    def record_manual_processing!(batch)
      event = batch.payroll_batch_processing_events.create!(
        event_id: "aire-manual-commit-#{batch.public_id}",
        status: "committed",
        occurred_at: processed_at,
        external_system: "cornerstone_payroll_manual",
        external_pay_period_id: external_pay_period_id,
        metadata: {
          recorded_by_user_id: actor.id,
          recorded_by_email: actor.email,
          note: processing_note,
          acknowledged_missing_categories: acknowledge_missing_categories
        }
      )
      AuditLog.record!(
        action: "payroll_batch.manually_processed",
        actor: actor,
        auditable: batch,
        event_category: "payroll",
        metadata: {
          event_id: event.event_id,
          status: event.status,
          cutoff_at: batch.cutoff_at.iso8601,
          processed_at: event.occurred_at.iso8601,
          external_system: event.external_system,
          external_pay_period_id: event.external_pay_period_id,
          note: processing_note,
          summary: batch.summary,
          issues: batch.issues
        }
      )
    end

    def finalized_payload(payload)
      payload.deep_dup.merge(
        finalized_by: finalized_by_payload,
        negative_adjustment_acknowledgement: negative_adjustment_note.presence,
        requires_negative_adjustment_review: requires_negative_adjustment_review(payload)
      ).compact
    end

    def finalized_by_payload
      return { kind: "system", name: "AIRE automatic payroll cutoff" } unless actor

      { id: actor.id, name: actor.full_name, email: actor.email }
    end

    def requires_negative_adjustment_review(payload)
      return unless (automated_cutoff || manual_calendar_lock) && payload.dig(:issues, :negative_adjustment_count).to_i.positive?

      true
    end

    # One more than the batches a lock reopen superseded for these dates.
    def reopen_generation
      PayrollBatchSupersession.joins(:payroll_batch)
        .where(payroll_batches: { start_date: start_date, end_date: end_date })
        .where("COALESCE(payroll_batches.payload->>'purpose', 'regular') = 'regular'")
        .count
    end

    def build_reference(cutoff)
      @manual_batch_reference || "AIRE-PAY-#{cutoff.strftime('%Y%m%d')}-#{SecureRandom.hex(6).upcase}"
    end
  end
end
