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

      # A SEND_STARTED row (aliased `started`) whose attempt may still reach Cornerstone: no SEND_RESOLVED
      # row for that same attempt number ends it, except an ambiguous one while its event is undelivered.
      # Rows written before resolutions were recorded carry none; they were all definitive.
      UNRESOLVED_SEND_STARTED_SQL = <<~SQL.squish
        started.auditable_type = 'PayrollOutboxEvent' AND started.action = :started
          AND NOT EXISTS (
            SELECT 1 FROM audit_logs resolved
            JOIN payroll_outbox_events resolved_event ON resolved_event.id = resolved.auditable_id
            WHERE resolved.auditable_type = 'PayrollOutboxEvent' AND resolved.auditable_id = started.auditable_id
              AND resolved.action = :resolved AND resolved.metadata->>'attempt' = started.metadata->>'attempt'
              AND (COALESCE(resolved.metadata->>'resolution', '') <> :ambiguous OR resolved_event.delivery_status = 'delivered')
          )
      SQL

      def unresolved_send_started_binds
        { started: OutboxDispatcher::SEND_STARTED, resolved: OutboxDispatcher::SEND_RESOLVED, ambiguous: OutboxDispatcher::AMBIGUOUS_RESOLUTION }
      end

      # Unresolved SEND_STARTED rows for post-boundary events, whatever the event's delivery status.
      def unresolved_send_attempts(effective_on)
        AuditLog.from("audit_logs started")
          .joins("JOIN payroll_outbox_events ON payroll_outbox_events.id = started.auditable_id")
          .joins("JOIN payroll_calendar_periods ON payroll_calendar_periods.id = payroll_outbox_events.payroll_calendar_period_id")
          .where("payroll_calendar_periods.end_date >= ?", effective_on.to_date)
          .where(UNRESOLVED_SEND_STARTED_SQL, **unresolved_send_started_binds)
          .select("started.*")
      end

      # Outbound finalized-batch events on post-boundary periods that a worker may still be sending.
      # Two independent signals, so neither a stale clock nor a lost database session can hide a send:
      #   * a pending or failed event with a delivery attempt inside the claim window (a worker has
      #     claimed but may not hold the send lock yet); and
      #   * a durable SEND_STARTED record that is not resolved (see UNRESOLVED_SEND_STARTED_SQL), however
      #     old and whatever the event's status. The record is committed under the send lock just before
      #     the HTTP call, so it survives the worker's database session (and its advisory lock) dying.
      #     Another attempt delivering the event does not end it: the paused worker may still send. An
      #     attempt ends with its own SEND_RESOLVED (an ambiguous one when the event is delivered), or
      #     when an operator reconciles it (OutboxSendReconciliation).
      def outbox_sends_possibly_outstanding_count(effective_on, now: Time.current)
        PayrollOutboxEvent
          .joins(:payroll_calendar_period)
          .where("payroll_calendar_periods.end_date >= ?", effective_on)
          .where(<<~SQL.squish, cutoff: now - OutboxDispatcher::CLAIM_TIMEOUT, **unresolved_send_started_binds)
            (payroll_outbox_events.delivery_status IN ('pending', 'failed') AND payroll_outbox_events.last_delivery_attempt_at > :cutoff)
            OR EXISTS (
              SELECT 1 FROM audit_logs started
              WHERE started.auditable_id = payroll_outbox_events.id AND #{UNRESOLVED_SEND_STARTED_SQL}
            )
          SQL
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

      # A request to judge, with the instant it was MADE. A deferred or uncertain outcome is recorded
      # when the call gave up (up to the HTTP timeout later), but a publication that arrives while the
      # call was still open answers the request, so everything is measured from the attempt.
      UnconfirmedRequest = Struct.new(:row, :since)

      # Requests whose outcome AIRE never confirmed: every deferred one (Cornerstone's answer was not
      # seen), every outcome marked delivery-uncertain (a transport failure after which Cornerstone may
      # still have committed it; only Cornerstone's own refusal is certain), and every ATTEMPTED record
      # whose own outcome row was never recorded (in flight, or the process died). An attempt is answered
      # only by an outcome carrying its exact request_id, never by another request's outcome. Attempts and
      # outcomes come from ONE statement so a single read cannot straddle a commit. Each request is judged
      # on its own: a newer expired request cannot hide an older one that is still live.
      def unconfirmed_requests(period)
        rows = AuditLog.where(action: [ LockControl::ATTEMPTED, LockControl::REQUESTED ], auditable: period).to_a
        outcomes, attempts = rows.partition { |row| row.action == LockControl::REQUESTED }
        made_at = attempts.filter_map { |attempt| (id = request_id_of(attempt)) && [ id, attempt.occurred_at ] }.to_h
        answered = outcomes.filter_map { |row| request_id_of(row) }.to_set
        unanswered = attempts.reject { |attempt| (id = request_id_of(attempt)) && answered.include?(id) }

        unconfirmed = outcomes.select { |row| row.outcome == "deferred" || row.metadata.is_a?(Hash) && row.metadata["delivery_uncertain"] }
        unconfirmed.map { |row| UnconfirmedRequest.new(row, made_at.fetch(request_id_of(row), row.occurred_at)) } +
          unanswered.map { |attempt| UnconfirmedRequest.new(attempt, attempt.occurred_at) }
      end

      def request_id_of(row)
        row.metadata.is_a?(Hash) ? row.metadata["request_id"].presence : nil
      end

      # Stays undelivered until Cornerstone publishes, or rejects a publication, that answers THIS
      # request (see publication_answers?), or its requested time passes. A publication or rejection
      # for anything else on the same period, including a newer schedule version, does not clear it.
      def unconfirmed_request_unresolved?(period, request, now:)
        return false if deferred_request_expired?(period, request, now: now)

        metadata = request.row.metadata.is_a?(Hash) ? request.row.metadata : {}
        recorded_against = metadata["schedule_version"]
        # A recorded version outside the publisher's bounds cannot be compared, so nothing answers it.
        requested_against = recorded_against.nil? ? nil : LockControl.safe_version(recorded_against)
        return true if !recorded_against.nil? && requested_against.nil?

        revisions = PayrollCalendarPeriodRevision
          .where(payroll_calendar_period_id: period.id)
          .where("created_at > ?", request.since)
        revisions = revisions.where("schedule_version > ?", requested_against) if requested_against
        # Versions in audit metadata are not trusted: compare in Ruby, never through a SQL integer cast, and
        # only versions the publisher could have accepted (LockControl.safe_version) count as evidence.
        rejections = AuditLog.where(action: LockControl::REJECTED, auditable: period).where("occurred_at > ?", request.since).to_a
        rejections.select! do |row|
          rejected = LockControl.safe_version(row.metadata.is_a?(Hash) ? row.metadata["schedule_version"] : nil)
          rejected && (requested_against.nil? || rejected > requested_against)
        end

        answered = revisions.any? { |revision| publication_answers?(period, request, revision.payload["cutoff_at"], revision.payload["cutoff_source"]) } ||
          rejections.any? { |row| publication_answers?(period, request, row.metadata["cutoff_at"], row.metadata["cutoff_source"]) }
        !answered
      end

      # Whether a publication (or a refused publication) asked for what this request asked for:
      # the same cutoff for a change, a cutoff at the moment of a lock-now, the policy cutoff for a
      # reset. Anything that cannot be matched is treated as unrelated.
      def publication_answers?(period, request, cutoff_at, cutoff_source)
        metadata = request.row.metadata || {}
        published = Time.iso8601(cutoff_at.to_s)
        # A change and a lock-now both publish an override; a reset publishes the policy cutoff. A publication
        # (or rejection) with the other source, or none, is unrelated even at the same instant.
        case metadata["requested_action"]
        when "change" then cutoff_source.to_s == "override" && published.to_i == Time.iso8601(metadata["requested_cutoff_at"].to_s).to_i
        when "lock_now"
          cutoff_source.to_s == "override" &&
            published.between?(request.since - 1.minute, request.since + PayrollCalendarPeriod::LOCK_NOW_GRACE)
        when "reset" then cutoff_source.to_s == "policy" && published.to_i == period.default_cutoff_at.to_i
        else false
        end
      rescue ArgumentError, TypeError
        false
      end

      def deferred_request_expired?(period, request, now:)
        metadata = request.row.metadata || {}
        deadline = case metadata["requested_action"]
        when "lock_now" then request.since + PayrollCalendarPeriod::LOCK_NOW_GRACE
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
