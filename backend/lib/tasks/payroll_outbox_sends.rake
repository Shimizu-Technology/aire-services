# frozen_string_literal: true

# Runbook: docs/PAYROLL_PERIOD_OWNERSHIP_FENCE.md, "Reconciling an outbox send attempt".
namespace :payroll do
  namespace :outbox_sends do
    desc "List unresolved outbox send attempts that block fence activation (NATIVE_EFFECTIVE_ON required)"
    task outstanding: :environment do
      attempts = Payroll::OutboxSendReconciliation.outstanding(native_effective_on: Date.iso8601(ENV.fetch("NATIVE_EFFECTIVE_ON")))
      puts JSON.pretty_generate(attempts)
    end

    desc "Reconcile one outbox send attempt that cannot end on its own (NATIVE_EFFECTIVE_ON, EVENT_ID, ATTEMPT, ACTOR email, REASON required)"
    task reconcile: :environment do
      actor = User.where("LOWER(email) = ?", ENV.fetch("ACTOR").strip.downcase).first!
      entry = Payroll::OutboxSendReconciliation.reconcile!(
        event_id: ENV.fetch("EVENT_ID"), attempt: ENV.fetch("ATTEMPT"), actor: actor, reason: ENV.fetch("REASON"),
        native_effective_on: ENV.fetch("NATIVE_EFFECTIVE_ON")
      )
      puts "Reconciled attempt #{entry.metadata['attempt']} of #{entry.metadata['event_id']} (audit log #{entry.id})"
    end
  end
end
