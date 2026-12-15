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
      #
      # Operational assumption: a claimed send starts and finishes inside
      # OutboxDispatcher::CLAIM_TIMEOUT. The dispatcher enforces it by refusing to start
      # the HTTP call once the claim is older than OutboxDispatcher::MAX_CLAIM_AGE_BEFORE_SEND,
      # so even a worker that stalled after claiming cannot send after the window closes.
      def outbox_sends_possibly_outstanding_count(effective_on, now: Time.current)
        PayrollOutboxEvent
          .joins(:payroll_calendar_period)
          .where(delivery_status: %w[pending failed])
          .where("payroll_calendar_periods.end_date >= ?", effective_on)
          .where("payroll_outbox_events.last_delivery_attempt_at > ?", now - OutboxDispatcher::CLAIM_TIMEOUT)
          .count
      end

      # Pending, deferred or still-unrecorded LockControl cutoff-change requests on
      # post-boundary calendar periods that Cornerstone has not yet republished.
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

          unconfirmed_requests(period).any? { |request| unconfirmed_request_unresolved?(period, request, now: now) }
        end
      end

      # Requests whose outcome AIRE never confirmed: every deferred one (Cornerstone's answer
      # was not seen), and every ATTEMPTED record with no outcome row after it (the request is
      # in flight, or the process died before recording one). Each is judged on its own, so a
      # newer request that has expired cannot hide an older one that is still live.
      def unconfirmed_requests(period)
        deferred = AuditLog.where(action: LockControl::REQUESTED, outcome: "deferred", auditable: period).to_a
        outcomes = AuditLog.where(action: LockControl::REQUESTED, auditable: period).pluck(:occurred_at)
        attempts = AuditLog.where(action: LockControl::ATTEMPTED, auditable: period).to_a
          .reject { |attempt| outcomes.any? { |recorded| recorded >= attempt.occurred_at } }
        deferred + attempts
      end

      # Stays undelivered until Cornerstone's publication or rejection of that request arrives, or its
      # requested time passes. A publication or rejection resolves it only if it is newer than the
      # schedule version the request was made against; rows written before that version was
      # recorded fall back to "anything after the request".
      def unconfirmed_request_unresolved?(period, request, now:)
        return false if deferred_request_expired?(period, request, now: now)

        requested_against = request.metadata.is_a?(Hash) ? request.metadata["schedule_version"] : nil
        revisions = PayrollCalendarPeriodRevision
          .where(payroll_calendar_period_id: period.id)
          .where("created_at > ?", request.occurred_at)
        revisions = revisions.where("schedule_version > ?", requested_against.to_i) if requested_against
        rejections = AuditLog
          .where(action: LockControl::REJECTED, auditable: period)
          .where("occurred_at > ?", request.occurred_at)
        rejections = rejections.where("(metadata->>'schedule_version')::integer > ?", requested_against.to_i) if requested_against

        !(revisions.exists? || rejections.exists?)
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
