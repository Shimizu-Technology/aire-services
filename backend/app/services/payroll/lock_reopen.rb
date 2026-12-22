# frozen_string_literal: true

module Payroll
  # Reopens a period AIRE already locked, when Cornerstone Payroll asks for it
  # with a reopen publication (cutoff_override.action "reopen" naming the
  # batch it replaces). Runs inside CalendarPeriodPublisher's transaction.
  #
  # Double-pay safety: the finalized batch is never deleted or rewritten. An
  # append-only PayrollBatchSupersession marks it replaced, so it stops
  # covering its dates (PayrollBatch.live) and its rows stop representing
  # hours (PayrollBatchEntry.effective). Reopening is refused once anything
  # could have paid those hours: a Cornerstone processing receipt, a manual
  # paycheck, a late-hours payment, an owner payment report or a settlement
  # decision made after the lock. A later locked period also blocks it.
  #
  # Lock order matches the scheduled finalizer: the publisher's advisory lock,
  # then this period row (taken by the publisher), then the batch finalization
  # advisory lock. Evidence commands take the batch lock first and refuse a
  # superseded batch under it, so they either commit before this check sees
  # them or see the supersession and stop.
  class LockReopen
    class ConflictError < StandardError; end
    class BusyError < StandardError; end

    # Cornerstone Payroll offers at most this many; the database enforces it too
    # (limit_payroll_batch_supersessions_per_period).
    MAX_REOPENS = 2
    # Kept as-is by a reopen; matches the database guard's protected columns.
    PROTECTED_FIELDS = %i[
      external_pay_period_id start_date end_date pay_date time_zone cutoff_days_before
      schema_version cutoff_rule cutoff_days previous_regular_pay_date lock_mode cutoff_enforcement_starts_on
    ].freeze

    LOCK_TIMEOUT = "5s"
    REASON = "lock_reopened"
    # Events that mean hours entered or left a payment path.
    # Routing events recorded before routing_source existed, and paths that don't
    # set it, count as automatic only with one of these reasons and no audit row
    # from SettlementCaseRouter (which a person's routing always has).
    LEGACY_AUTOMATIC_ROUTING_REASONS = [
      "Next published regular payroll", "no_settlement_delta_at_target_cutoff", "held_again_at_target_cutoff", REASON
    ].freeze
    PAYMENT_EVENT_TYPES = %w[
      imported committed payment_prepared payment_issued payment_failed payment_voided
      payment_returned payment_cancelled settled marked_not_payable
    ].freeze
    attr_reader :supersession

    def initialize(period:, attributes:, now:)
      @period = period
      @attributes = attributes
      @now = now
      @details = attributes.fetch(:cutoff_override)
    end

    def call!(new_attributes = {})
      batch = validate_period!
      reject_protected_changes!(new_attributes)
      take_batch_lock!(batch)
      reject_claims!(batch)
      @supersession = PayrollBatchSupersession.create!(
        payroll_batch: batch,
        payroll_calendar_period: @period,
        reopen_id: @details.fetch("override_id"),
        publication_id: @attributes.fetch(:publication_id),
        schedule_version: @attributes.fetch(:schedule_version),
        reason: @details.fetch("reason"),
        set_by: @details.fetch("set_by"),
        previous_cutoff_at: @period.cutoff_at,
        new_cutoff_at: @attributes.fetch(:cutoff_at),
        superseded_at: @now
      )
      busy_on_lock_conflict do
        reopen_settlement_cases!(batch)
        take_send_lock!
        supersede_undelivered_events!(batch)
      end
      record_audit!(batch)
      @supersession
    end

    private

    def validate_period!
      batch = @period.payroll_batch
      expected = @details["supersedes_payroll_batch_id"].to_s
      unless @period.status == "finalized" && batch
        raise ConflictError, "This period is not locked, so there is nothing to reopen"
      end
      unless batch.public_id == expected
        raise ConflictError, "This period is locked as batch #{batch.public_id}, not #{expected}. Refresh and try again."
      end
      raise ConflictError, "Only scheduled locks can be reopened" unless @period.scheduled_lock_enforced?
      raise ConflictError, "This batch was already reopened" if batch.superseded?
      if @period.payroll_batch_supersessions.count >= MAX_REOPENS
        raise ConflictError, "This period was already reopened #{MAX_REOPENS} times"
      end
      unless @attributes.fetch(:cutoff_at) > @period.cutoff_at
        raise ConflictError, "The new lock time must be after the lock being reopened"
      end

      batch
    end

    # A finalized event for this batch that hasn't reached Cornerstone is never
    # sent. A send already in flight can't overwrite this (OutboxDispatcher), and
    # Cornerstone refuses the replaced batch if that send lands.
    # A deadlock or lock timeout after the batch lock (settlement cases, the
    # send lock, outbox rows) is the same "busy, retry" answer as before it.
    def busy_on_lock_conflict
      yield
    rescue ActiveRecord::Deadlocked, ActiveRecord::LockWaitTimeout
      raise BusyError, "Payroll finalization is busy. Retry this publication."
    end

    # Rows are locked in id order. The dispatcher's claim and the enqueue
    # reservation each lock a single event row and no other outbox row, so they
    # can't form a cycle with this.
    def supersede_undelivered_events!(batch)
      @period.payroll_outbox_events
        .where(delivery_status: %w[pending failed])
        .where("payload->'payroll_batch'->>'id' = ?", batch.public_id)
        .order(:id).lock.to_a.each do |event|
          event.update!(delivery_status: "superseded", next_delivery_attempt_at: nil, delivery_enqueued_until: nil,
            last_error: "Replaced when the lock was reopened")
        end
    end

    # A reopen keeps the period's identity and dates; only the lock time moves.
    # The database refuses anything else (protect_payroll_calendar_period_after_cutoff),
    # so refuse it here as a recorded 409 instead of a server error.
    def reject_protected_changes!(new_attributes)
      changed = PROTECTED_FIELDS.select do |field|
        next false unless new_attributes.key?(field)

        cast = PayrollCalendarPeriod.type_for_attribute(field.to_s).cast(new_attributes[field])
        cast != @period.public_send(field)
      end
      return if changed.empty?

      raise ConflictError, "A reopen can only move the lock time. Change #{changed.map { |field| field.to_s.humanize(capitalize: false) }.to_sentence} separately."
    end

    # A send of this batch's event that already passed its last check holds the
    # shared send lock until its HTTP call ends (OutboxDispatcher#with_send_lock).
    # Taking it exclusively means no such send is in flight; one that starts
    # after this commits re-reads the event and sees it superseded.
    def take_send_lock!
      return if PeriodOwnershipFence.try_exclusive_send_lock!

      raise BusyError, "A payroll batch is being sent to Cornerstone Payroll right now. Retry this publication."
    end

    # Both waits share the 5-second bound and answer busy (503), never a 500.
    def take_batch_lock!(batch)
      connection = ActiveRecord::Base.connection
      previous_timeout = connection.select_value("SHOW lock_timeout")
      connection.execute("SET LOCAL lock_timeout = '#{LOCK_TIMEOUT}'")
      connection.execute("SELECT pg_advisory_xact_lock(#{BatchFinalizer::ADVISORY_LOCK_KEY})")
      # Receipts and new settlement cases take this row FOR SHARE first, so one
      # committed before this check sees it, and any later one sees the supersession.
      PayrollBatch.lock.find(batch.id)
      connection.execute("SET LOCAL lock_timeout = #{connection.quote(previous_timeout)}")
    rescue ActiveRecord::LockWaitTimeout, ActiveRecord::Deadlocked
      raise BusyError, "Payroll finalization is busy. Retry this publication."
    end

    def reject_claims!(batch)
      if batch.payroll_batch_processing_events.exists? || batch.payroll_entry_processing_events.exists?
        refuse!("Cornerstone Payroll already imported or processed batch #{batch.public_id}")
      end
      later = PayrollBatch.regular.where("start_date > ?", @period.end_date).order(:start_date, :id).first
      refuse!("A later pay period is already locked (#{later.public_id})") if later
      kind = claim_kind(batch)
      refuse!("A #{kind} for these hours was recorded after the lock") if kind
    end

    def claim_kind(batch)
      cutoff = batch.cutoff_at
      entry_ids = batch_entry_ids(batch)
      return "manual paycheck" if overlapping?(PayrollManualAllocationRevision.where("recorded_at > ?", cutoff).distinct.pluck(:source_time_entry_id), entry_ids)

      supplemental = PayrollBatchEntry.joins(:payroll_batch)
        .where("payroll_batches.payload->>'purpose' = 'supplemental'")
        .where("payroll_batch_entries.created_at > ?", cutoff)
        .distinct.pluck(:source_time_entry_id)
      return "late-hours payment" if overlapping?(supplemental, entry_ids) || PayrollLateHoursRetirement.exists?(origin_payroll_calendar_period: @period)

      attested = PayrollPaymentAttestation.where("created_at > ? OR updated_at > ?", cutoff, cutoff).distinct.pluck(:time_entry_id)
      return "owner payment report" if overlapping?(attested, entry_ids)

      "settlement change" if settlement_changed?(batch)
    end

    def batch_entry_ids(batch)
      (batch.payroll_batch_entries.distinct.pluck(:source_time_entry_id) +
        batch.payroll_batch_exclusions.distinct.pluck(:source_time_entry_id)).to_set
    end

    def related_cases(batch)
      PayrollSettlementCase.where(origin_payroll_batch: batch)
        .or(PayrollSettlementCase.where(target_payroll_calendar_period: @period))
        .or(PayrollSettlementCase.where(included_payroll_batch: batch))
        .or(PayrollSettlementCase.where(original_work_date: @period.start_date..@period.end_date))
    end

    def settlement_changed?(batch)
      related_cases(batch).includes(:payroll_settlement_case_events).find_each.any? do |settlement_case|
        next true if settlement_case.destination_kind == "supplemental"
        next true if settlement_case.status.in?(%w[settled not_payable])
        next true if settlement_case.status == "in_payroll" && settlement_case.included_payroll_batch_id != batch.id

        settlement_case.payroll_settlement_case_events.any? do |event|
          next false unless event.occurred_at > batch.cutoff_at || event.created_at > batch.cutoff_at
          next true if PAYMENT_EVENT_TYPES.include?(event.event_type)
          next true if event.event_type == "included" && event.metadata["payroll_batch_id"] != batch.public_id

          human_routing?(event)
        end
      end
    end

    # Provenance comes from the code path that routed the case, never from the
    # reason text alone: a person can type any reason.
    def human_routing?(event)
      return false unless event.event_type.in?(%w[routed rerouted])

      case event.metadata["routing_source"]
      when SettlementCaseCoordinator::AUTOMATIC_ROUTING then false
      when SettlementCaseCoordinator::MANUAL_ROUTING then true
      else
        !LEGACY_AUTOMATIC_ROUTING_REASONS.include?(event.metadata["reason"].to_s) ||
          AuditLog.where(action: "payroll_settlement_case.#{event.event_type}")
            .where("metadata->>'event_id' = ?", event.event_id).exists?
      end
    end

    def overlapping?(entry_ids, batch_entry_ids)
      return false if entry_ids.empty?
      return true if entry_ids.any? { |id| batch_entry_ids.include?(id) }

      range = @period.start_date..@period.end_date
      TimeEntry.where(id: entry_ids).find_each.any? { |entry| PayableIntervals.overlaps?(entry, range) }
    end

    def refuse!(message)
      raise ConflictError, "#{message}, so this lock can't be reopened. Use Pay late hours instead."
    end

    # The batch's own cases close as superseded, so its held time becomes
    # ordinary approvable time again. Cases from earlier batches it took in,
    # held again or sent back return to this period, so the next lock sees
    # them exactly as the reopened one did.
    def reopen_settlement_cases!(batch)
      metadata = { reason: REASON, reopen_id: @supersession.reopen_id, payroll_batch_id: batch.public_id,
                   routing_source: SettlementCaseCoordinator::AUTOMATIC_ROUTING }
      PayrollSettlementCase.where(origin_payroll_batch: batch).active.lock.order(:id).each do |settlement_case|
        SettlementCaseCoordinator.transition!(
          settlement_case, status: "superseded", resolved_at: @now, event_type: "superseded", actor: nil, metadata: metadata
        )
      end

      PayrollSettlementCase.where.not(origin_payroll_batch: batch).where(target_payroll_calendar_period: @period)
        .or(PayrollSettlementCase.where.not(origin_payroll_batch: batch).where(included_payroll_batch: batch))
        .lock.order(:id).each do |settlement_case|
          restore_to_period!(settlement_case, batch, metadata)
        end

      PayrollSettlementCase.where.not(origin_payroll_batch: batch)
        .where(status: "open", destination_kind: "unassigned").lock.order(:id).each do |settlement_case|
          last = settlement_case.payroll_settlement_case_events.reorder(:id).last
          next unless last&.event_type == "rerouted" && last.metadata["payroll_batch_id"] == batch.public_id &&
            last.metadata["reason"] == "no_settlement_delta_at_target_cutoff"

          back_to_period!(settlement_case, metadata)
        end
    end

    def restore_to_period!(settlement_case, batch, metadata)
      last = settlement_case.payroll_settlement_case_events.reorder(:id).last
      case settlement_case.status
      when "in_payroll"
        return unless settlement_case.included_payroll_batch_id == batch.id

        back_to_period!(settlement_case, metadata)
      when "superseded"
        return unless last&.event_type == "superseded" && last.metadata["payroll_batch_id"] == batch.public_id &&
          last.metadata["reason"] == "held_again_at_target_cutoff"

        back_to_period!(settlement_case, metadata)
      end
    end

    def back_to_period!(settlement_case, metadata)
      SettlementCaseCoordinator.transition!(
        settlement_case,
        status: "scheduled",
        destination_kind: "regular",
        target_payroll_calendar_period: @period,
        target_external_pay_period_id: @period.external_pay_period_id,
        included_payroll_batch: nil,
        resolved_at: nil,
        action_due_on: @period.pay_date,
        event_type: "rerouted",
        actor: nil,
        metadata: metadata.merge(target_external_pay_period_id: @period.external_pay_period_id)
      )
    end

    def record_audit!(batch)
      details = {
        external_pay_period_id: @period.external_pay_period_id,
        payroll_batch_id: batch.public_id,
        reopen_id: @supersession.reopen_id,
        reason: @supersession.reason,
        set_by: @supersession.set_by,
        previous_cutoff_at: @supersession.previous_cutoff_at.iso8601,
        new_cutoff_at: @supersession.new_cutoff_at.iso8601,
        schedule_version: @supersession.schedule_version,
        publication_id: @supersession.publication_id
      }
      AuditLog.record!(action: "payroll_batch.superseded", actor: nil, actor_kind: "integration", source: "integration",
                       event_category: "payroll", auditable: batch, metadata: details)
      AuditLog.record!(action: "payroll_calendar_period.lock_reopened", actor: nil, actor_kind: "integration", source: "integration",
                       event_category: "payroll", auditable: @period, metadata: details)
    end
  end
end
