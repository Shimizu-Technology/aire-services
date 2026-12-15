# frozen_string_literal: true

module Payroll
  # Operator path for an outbox send attempt that cannot end on its own: its worker died after
  # SEND_STARTED (so it never recorded SEND_RESOLVED), or it ended ambiguously and the event will not be
  # delivered (for example a 503 followed by repeated 4xx refusals). Fence activation counts such an
  # attempt however old it is (PeriodOwnershipFence::Inventory), so only this audited step clears it.
  #
  # It never clears a live attempt: it refuses while any worker holds the send lock, and for attempts
  # that started less than MIN_AGE ago. The operator states why the attempt cannot still reach
  # Cornerstone Payroll (normally after checking Cornerstone's receipt log for the event id).
  # Runbook: docs/PAYROLL_PERIOD_OWNERSHIP_FENCE.md, "Reconciling an outbox send attempt".
  class OutboxSendReconciliation
    MIN_AGE = 15.minutes
    REASON_MAX = 500

    class Error < StandardError; end

    class << self
      # Unresolved attempts on post-boundary events, oldest first, for the operator to review.
      def outstanding(native_effective_on:)
        PeriodOwnershipFence::Inventory.unresolved_send_attempts(native_effective_on)
          .reorder("started.occurred_at, started.id").map { |row| describe(row) }
      end

      def reconcile!(event_id:, attempt:, actor:, reason:, now: Time.current)
        reason = reason.to_s.strip
        raise Error, "A reason is required" if reason.blank?
        raise Error, "The reason must be #{REASON_MAX} characters or fewer" if reason.length > REASON_MAX
        raise Error, "Only an active payroll administrator can reconcile a send" unless actor.is_a?(User) && actor.can_manage_payroll? && actor.is_active?

        attempt_number = Integer(attempt.to_s, 10, exception: false)
        raise Error, "The attempt must be a positive whole number" unless attempt_number&.positive?

        PayrollOutboxEvent.transaction do
          event = PayrollOutboxEvent.lock.find_by(event_id: event_id.to_s)
          raise Error, "No outbox event #{event_id}" unless event
          # A worker that still has its database session holds this lock for its whole send.
          raise Error, "An outbox send is in progress; try again once it finishes" unless PeriodOwnershipFence.try_exclusive_send_lock!

          started = unresolved_started(event, attempt_number)
          raise Error, "Attempt #{attempt_number} of #{event.event_id} has no unresolved send_started record" unless started
          if started.occurred_at > now - MIN_AGE
            raise Error, "Attempt #{attempt_number} started less than #{MIN_AGE.inspect} ago and may still be sending"
          end

          AuditLog.record!(
            action: OutboxDispatcher::SEND_RESOLVED, actor: actor, actor_kind: "user", source: "admin",
            event_category: "integration", auditable: event, occurred_at: now,
            metadata: {
              event_id: event.event_id, attempt: started.metadata["attempt"], resolution: "reconciled", reason: reason,
              send_started_audit_log_id: started.id, send_started_at: started.occurred_at.iso8601(6),
              prior_resolution: prior_resolution(event, started), delivery_status: event.delivery_status
            }.compact
          )
        end
      end

      private

      def unresolved_started(event, attempt_number)
        AuditLog.from("audit_logs started")
          .where("started.auditable_id = ?", event.id)
          .where("started.metadata->>'attempt' = ?", attempt_number.to_s)
          .where(PeriodOwnershipFence::Inventory::UNRESOLVED_SEND_STARTED_SQL, **PeriodOwnershipFence::Inventory.unresolved_send_started_binds)
          .select("started.*")
          .order("started.id")
          .first
      end

      def prior_resolution(event, started)
        AuditLog.where(action: OutboxDispatcher::SEND_RESOLVED, auditable: event)
          .where("metadata->>'attempt' = ?", started.metadata["attempt"].to_s)
          .order(:id).last&.metadata&.fetch("resolution", nil)
      end

      def describe(row)
        event = PayrollOutboxEvent.find_by(id: row.auditable_id)
        {
          event_id: event&.event_id,
          attempt: row.metadata["attempt"],
          started_at: row.occurred_at.iso8601,
          claimed_at: row.metadata["claimed_at"],
          delivery_status: event&.delivery_status,
          prior_resolution: event && prior_resolution(event, row)
        }
      end
    end
  end
end
