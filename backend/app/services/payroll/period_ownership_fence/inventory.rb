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

      def pending_finalizers_count(effective_on)
        PayrollCalendarPeriod.where(status: %w[scheduled failed]).where("end_date >= ?", effective_on).count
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

          recent = AuditLog
            .where(action: LockControl::REQUESTED, auditable: period)
            .where("occurred_at > ?", now - 1.minute)
            .order(occurred_at: :desc, id: :desc)
            .first
          recent&.outcome == "deferred"
        end
      end
    end
  end
end
