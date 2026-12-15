# frozen_string_literal: true

module Payroll
  module PeriodOwnershipFence
    # Audits every AIRE in-flight category on or after `native_effective_on`,
    # plus any calendar period or regular batch that spans the boundary date.
    module Inventory
      POST_BOUNDARY_SAMPLE_LIMIT = 25

      module_function

      def snapshot(native_effective_on:, precreated_drafts: 0, now: Time.current)
        effective_on = native_effective_on.to_date
        {
          "open_shifts" => open_shifts_count(effective_on),
          "pending_finalizers" => pending_finalizers_count(effective_on),
          "in_flight_batches" => in_flight_batches_count(effective_on),
          "in_flight_imports" => in_flight_imports_count(effective_on),
          "undelivered_calendar_publications" => undelivered_calendar_publications_count(effective_on, now: now),
          "precreated_drafts" => precreated_drafts
        }
      end

      def boundary_spanning_periods(native_effective_on)
        effective_on = native_effective_on.to_date
        calendars = PayrollCalendarPeriod
          .where("start_date < ? AND end_date >= ?", effective_on, effective_on)
          .order(:start_date, :id)
          .pluck(:external_pay_period_id)
        batches = PayrollBatch.regular
          .where("start_date < ? AND end_date >= ?", effective_on, effective_on)
          .order(:start_date, :id)
          .pluck(:public_id)
        { calendar_period_ids: calendars, payroll_batch_ids: batches }
      end

      def open_shifts_count(effective_on)
        TimeEntry.clocked_in.where("work_date >= ?", effective_on).count
      end

      # Any AIRE time entry (finished, pending, approved, denied, or open) on or
      # after native_effective_on. Checked locally before fencing so completed
      # shifts or future manual entries can never be orphaned between AIRE and Payroll.
      def post_boundary_time_entries_scope(effective_on)
        TimeEntry.where("work_date >= ?", effective_on.to_date)
      end

      def post_boundary_time_entries_count(effective_on)
        post_boundary_time_entries_scope(effective_on).count
      end

      def post_boundary_time_entry_ids(effective_on, limit: POST_BOUNDARY_SAMPLE_LIMIT)
        post_boundary_time_entries_scope(effective_on)
          .order(:work_date, :id)
          .limit(limit)
          .pluck(:id)
      end

      # The finalizer worker only picks up scheduled-lock periods (PayrollCalendarPeriod.due_at),
      # so a manual-lock period never counts, whatever its status. Eligible periods count
      # even before their cutoff is due.
      def pending_finalizers_count(effective_on)
        PayrollCalendarPeriod.scheduled_locks
          .where(status: %w[scheduled failed])
          .where("end_date >= ?", effective_on)
          .count
      end

      # Finalized regular batches covering >= effective_on that have not reached a
      # committed or payment_issued receipt in Cornerstone Payroll.
      def in_flight_batches_count(effective_on)
        terminal_batch_ids = PayrollBatchProcessingEvent
          .where(status: %w[committed payment_issued])
          .select(:payroll_batch_id)
        PayrollBatch.regular
          .where("end_date >= ?", effective_on)
          .where.not(id: terminal_batch_ids)
          .count
      end

      # Outbound finalized-batch events still awaiting delivery to Cornerstone
      # plus active payroll time-summary exports covering >= effective_on.
      def in_flight_imports_count(effective_on)
        pending_outbox = PayrollOutboxEvent
          .joins(:payroll_calendar_period)
          .where(delivery_status: %w[pending failed])
          .where("payroll_calendar_periods.end_date >= ?", effective_on)
          .count
        active_summaries = active_summary_exports_scope(effective_on).count
        pending_outbox + active_summaries
      end

      def active_summary_exports_scope(effective_on)
        ReportExport
          .where(export_type: "payroll_time_summary", state: "active")
          .where("end_date >= ?", effective_on)
      end

      # Outbound finalized-batch events on post-boundary periods that a worker may
      # still be sending. A claim commits before its HTTP call and nothing records
      # the claim as resolved until the send finishes, so activation cannot tell a
      # claim that is about to send from one that already did. A delivery attempt
      # inside the claim window is therefore treated as possibly outstanding.
      def outbox_sends_possibly_outstanding_count(effective_on, now: Time.current)
        PayrollOutboxEvent
          .joins(:payroll_calendar_period)
          .where(delivery_status: %w[pending failed])
          .where("payroll_calendar_periods.end_date >= ?", effective_on)
          .where("payroll_outbox_events.last_delivery_attempt_at > ?", now - OutboxDispatcher::CLAIM_TIMEOUT)
          .count
      end

      # Pending or deferred LockControl cutoff-change requests on post-boundary
      # calendar periods that Cornerstone has not yet republished.
      def undelivered_calendar_publications_count(effective_on, now: Time.current)
        periods = PayrollCalendarPeriod
          .where("end_date >= ?", effective_on)
          .where.not(status: "finalized")
          .to_a
        return 0 if periods.empty?

        periods.count do |period|
          state = LockControl.new(period: period, now: now).state
          pending = state[:pending_change]
          next true if pending && pending[:state] == "pending"

          deferred_request_unresolved?(period, now: now)
        end
      end

      # A deferred request (AIRE could not confirm Cornerstone's answer) may still
      # be published after the duplicate-request guard in LockControl#request! has
      # lapsed, so it stays undelivered until a publication or rejection arrives or
      # its requested time passes.
      def deferred_request_unresolved?(period, now:)
        request = AuditLog
          .where(action: LockControl::REQUESTED, outcome: "deferred", auditable: period)
          .order(occurred_at: :desc, id: :desc)
          .first
        return false unless request
        return false if deferred_request_expired?(period, request, now: now)

        published = PayrollCalendarPeriodRevision
          .where(payroll_calendar_period_id: period.id)
          .where("created_at > ?", request.occurred_at)
          .exists?
        rejected = AuditLog
          .where(action: LockControl::REJECTED, auditable: period)
          .where("occurred_at > ?", request.occurred_at)
          .exists?
        !(published || rejected)
      end

      def deferred_request_expired?(period, request, now:)
        metadata = request.metadata || {}
        deadline = case metadata["requested_action"]
        when "lock_now" then request.occurred_at + PayrollCalendarPeriod::LOCK_NOW_GRACE
        when "change" then Time.iso8601(metadata["requested_cutoff_at"].to_s)
        else period.default_cutoff_at
        end
        deadline <= now
      rescue ArgumentError
        period.cutoff_at <= now
      end
    end
  end
end
