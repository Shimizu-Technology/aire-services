# frozen_string_literal: true

require "rails_helper"
require_relative "../../support/payroll_cutoff_override_helpers"

RSpec.describe Payroll::LockReopen do
  include ActiveSupport::Testing::TimeHelpers
  include PayrollCutoffOverrideHelpers

  let(:guam) { ActiveSupport::TimeZone["Pacific/Guam"] }
  let(:dates) { ended_period_dates }
  let(:base) { policy_publication(dates) }
  let(:employee) { create(:user, :employee, first_name: "Ana", last_name: "Reopen") }
  let(:category) { create(:time_category, name: "Operations") }
  let(:next_external_id) { "6c6f636b-0000-4000-8000-0000000000f2" }
  let(:next_dates) do
    start_date = dates.fetch(:end_date) + 1
    end_date = start_date.day == 1 ? start_date.change(day: 15) : start_date.end_of_month
    { start_date: start_date, end_date: end_date, pay_date: end_date + 10 }
  end
  let(:period) { PayrollCalendarPeriod.find_by!(external_pay_period_id: base.fetch(:external_pay_period_id)) }
  # The policy cutoff is two days ahead, inside the admin bounds.
  let(:new_cutoff) { Time.iso8601(base.fetch(:cutoff_at)) }

  def work_time(work_date, hour)
    guam.local(work_date.year, work_date.month, work_date.day, hour)
  end

  def clocked_entry(day_offset)
    work_date = dates.fetch(:start_date) + day_offset
    create(:time_entry, user: employee, time_category: category, work_date: work_date,
      start_time: work_time(work_date, 8), end_time: work_time(work_date, 16),
      entry_method: "clock", clock_source: "kiosk", approval_status: nil, overtime_status: "none",
      created_at: 2.days.ago, updated_at: 2.days.ago)
  end

  def pending_manual_entry(day_offset)
    work_date = dates.fetch(:start_date) + day_offset
    create(:time_entry, user: employee, time_category: category, work_date: work_date,
      start_time: work_time(work_date, 9), end_time: work_time(work_date, 13),
      entry_method: "manual", approval_status: "pending", overtime_status: "none",
      created_at: 2.days.ago, updated_at: 2.days.ago)
  end

  # Lock the period now (as the 35 pending shifts were) and run the finalizer.
  def lock_now!
    locked_at = (PayrollClockHelpers.database_clock + 1.second).change(usec: 0)
    PayrollClockHelpers.wait_for_database_cutoff(locked_at)
    @lock_publication = override_publication(base, cutoff_at: locked_at, action: "lock_now")
    Payroll::CalendarPeriodPublisher.new(@lock_publication).call
    travel_to(locked_at + 1.minute) { Payroll::ScheduledCutoffFinalizer.call_due }
    period.reload.payroll_batch
  end

  def reopen_publication(batch, cutoff_at: new_cutoff, version: 3, reason: "Give managers more time to approve")
    override_publication(base, cutoff_at: cutoff_at, action: "reopen", version: version, reason: reason).tap do |publication|
      publication[:cutoff_override][:supersedes_payroll_batch_id] = batch.public_id
      publication[:cutoff_override][:previous_cutoff_at] = (@lock_publication || base).fetch(:cutoff_at)
    end
  end

  def reopen!(batch, **options)
    Payroll::CalendarPeriodPublisher.new(reopen_publication(batch, **options)).call
  end

  def finalize_at_new_cutoff!
    results = travel_to(new_cutoff + 1.minute) { Payroll::ScheduledCutoffFinalizer.call_due }
    batch = period.reload.payroll_batch
    raise "new lock did not finalize: #{results.inspect}" unless batch

    batch
  end

  before do
    configure_lock_rollout!(dates)
    Payroll::CalendarPeriodPublisher.new(base).call
    Payroll::CalendarPeriodPublisher.new(policy_publication(next_dates, external_id: next_external_id)).call
  end

  describe "reopen and re-lock" do
    let!(:approved) { clocked_entry(2) }
    let!(:pending) { pending_manual_entry(3) }

    it "supersedes the batch, frees its held time, and locks again as a new batch that pays each hour once" do
      first = lock_now!
      expect(first.payroll_batch_entries.pluck(:source_time_entry_id)).to eq([ approved.id ])
      held = PayrollSettlementCase.find_by!(origin_payroll_batch: first, source_time_entry_id: pending.id)
      expect(held).to have_attributes(status: "scheduled", target_external_pay_period_id: next_external_id)
      expect(pending.reload.payroll_locked?).to be(true)
      first_attributes = first.attributes

      reopen!(first)

      period.reload
      expect(period).to have_attributes(status: "scheduled", payroll_batch_id: nil, finalized_at: nil, schedule_version: 3)
      expect(period.cutoff_at).to eq(new_cutoff)
      expect(PayrollBatch.find(first.id).attributes).to eq(first_attributes)
      expect(first.reload.payroll_batch_supersession).to have_attributes(
        payroll_calendar_period_id: period.id, reason: "Give managers more time to approve", schedule_version: 3
      )
      expect(first.payroll_batch_supersession.set_by).to include("name" => "Chels", "system" => "cornerstone_payroll")
      expect(PayrollBatch.regular).not_to include(first)
      expect(PayrollBatchEntry.effective.where(payroll_batch: first)).to be_empty
      expect(held.reload).to have_attributes(status: "superseded")
      expect(held.payroll_settlement_case_events.reorder(:id).last).to have_attributes(
        event_type: "superseded", from_status: "scheduled", to_status: "superseded"
      )
      expect(held.payroll_settlement_case_events.reorder(:id).last.metadata).to include("reason" => "lock_reopened", "payroll_batch_id" => first.public_id)
      expect(pending.reload.payroll_locked?).to be(false)
      expect(AuditLog.where(action: "payroll_calendar_period.lock_reopened", auditable: period)).to exist
      expect(AuditLog.where(action: "payroll_batch.superseded", auditable: first)).to exist
      expect(period.as_contract_json[:lock_reopens]).to contain_exactly(include(payroll_batch_id: first.public_id))

      # A manager approves the held shift, then AIRE locks at the new time.
      pending.update!(approval_status: "approved", approved_by: create(:user, :admin), approved_at: Time.current)
      second = finalize_at_new_cutoff!

      expect(second).to be_present
      expect(second.public_id).not_to eq(first.public_id)
      expect(second.payroll_batch_entries.pluck(:source_time_entry_id)).to contain_exactly(approved.id, pending.id)
      events = period.payroll_outbox_events.order(:id).to_a
      expect(events.size).to eq(2)
      expect(events.last.payload).to include("event_type" => "payroll_batch.finalized")
      expect(events.last.payload.dig("payroll_batch", "id")).to eq(second.public_id)
      expect(events.last.event_id).not_to eq(events.first.event_id)
      expect(events.last.payload.dig("payroll_period", "schedule_version")).to eq(3)

      # Each entry is represented once in the live ledger, never in both batches.
      represented = PayrollBatchEntry.effective.where(source_time_entry_id: [ approved.id, pending.id ])
      expect(represented.group(:source_time_entry_id).count).to eq(approved.id => 1, pending.id => 1)
      expect(represented.distinct.pluck(:payroll_batch_id)).to eq([ second.id ])
    end

    it "brings a carryover the reopened batch took in back to the period, so the new lock pays it once" do
      earlier_end = dates.fetch(:start_date) - 1
      earlier_start = earlier_end.day == 15 ? earlier_end.beginning_of_month : earlier_end.change(day: 16)
      earlier = PayrollBatch.create!(
        public_id: "AIRE-EARLIER-#{SecureRandom.hex(4)}", start_date: earlier_start, end_date: earlier_end,
        cutoff_at: 20.days.ago, finalized_at: 20.days.ago, checksum: "c" * 64, schema_version: "2.0",
        payload: {}, summary: {}, issues: {}
      )
      late = create(:time_entry, user: employee, time_category: category, work_date: earlier_end,
        start_time: work_time(earlier_end, 8), end_time: work_time(earlier_end, 12),
        entry_method: "clock", clock_source: "kiosk", approval_status: nil, overtime_status: "none",
        created_at: 2.days.ago, updated_at: 2.days.ago)
      carried = PayrollSettlementCase.create!(
        source_time_entry_id: late.id, source_time_entry_version: late.lock_version, source_user_id: employee.id,
        origin_payroll_batch: earlier, origin_reason: "created_after_cutoff", original_work_date: earlier_end,
        held_total_hours: 4, action_due_on: period.pay_date, source_snapshot: {}, status: "scheduled",
        destination_kind: "regular", target_payroll_calendar_period: period,
        target_external_pay_period_id: period.external_pay_period_id
      )

      first = lock_now!
      expect(carried.reload).to have_attributes(status: "in_payroll", included_payroll_batch_id: first.id)

      reopen!(first)
      expect(carried.reload).to have_attributes(status: "scheduled", included_payroll_batch_id: nil,
                                                target_payroll_calendar_period_id: period.id)
      expect(carried.payroll_settlement_case_events.reorder(:id).last).to have_attributes(event_type: "rerouted")

      second = finalize_at_new_cutoff!
      expect(carried.reload).to have_attributes(status: "in_payroll", included_payroll_batch_id: second.id)
      expect(PayrollBatchEntry.effective.where(source_time_entry_id: late.id).distinct.pluck(:payroll_batch_id)).to eq([ second.id ])
    end
  end

  describe "refusals" do
    let!(:approved) { clocked_entry(2) }

    it "refuses after Cornerstone imported the batch" do
      first = lock_now!
      first.payroll_batch_processing_events.create!(event_id: SecureRandom.uuid, status: "imported",
        external_system: "cornerstone_payroll", occurred_at: Time.current)

      expect { reopen!(first) }.to raise_error(Payroll::CalendarPeriodPublisher::ConflictError, /already imported or processed/)
      expect(period.reload.status).to eq("finalized")
      expect(first.reload).not_to be_superseded
    end

    it "refuses after a late-hours payment for these hours" do
      first = lock_now!
      supplemental = PayrollBatch.create!(
        public_id: "AIRE-LATE-#{SecureRandom.hex(4)}", start_date: first.start_date, end_date: first.end_date,
        cutoff_at: Time.current, finalized_at: Time.current, checksum: "a" * 64, schema_version: "2.0",
        payload: { "purpose" => "supplemental" }, summary: {}, issues: {}
      )
      row = first.payroll_batch_entries.first.attributes.except("id", "payroll_batch_id", "created_at", "updated_at")
      supplemental.payroll_batch_entries.create!(row)

      expect { reopen!(first) }.to raise_error(Payroll::CalendarPeriodPublisher::ConflictError, /late-hours payment/)
    end

    it "refuses after a manual paycheck for these hours" do
      first = lock_now!
      ActiveRecord::Base.connection.execute("SET LOCAL session_replication_role = replica")
      ActiveRecord::Base.connection.execute(<<~SQL)
        INSERT INTO payroll_manual_allocation_revisions (payroll_manual_allocation_id, source_time_entry_id, recorded_at, snapshot)
        VALUES (0, #{approved.id}, NOW() + interval '1 minute', '{}')
      SQL
      ActiveRecord::Base.connection.execute("SET LOCAL session_replication_role = origin")

      expect { reopen!(first) }.to raise_error(Payroll::CalendarPeriodPublisher::ConflictError, /manual paycheck/)
    end

    it "refuses after a person routed a held case somewhere else" do
      pending = pending_manual_entry(4)
      first = lock_now!
      held = PayrollSettlementCase.find_by!(origin_payroll_batch: first, source_time_entry_id: pending.id)
      Payroll::SettlementCaseCoordinator.transition!(held, status: "scheduled", destination_kind: "supplemental",
        target_payroll_calendar_period: nil, target_external_pay_period_id: "42", event_type: "rerouted",
        actor: create(:user, :admin), metadata: { reason: "Pay it on the late-hours run" })

      expect { reopen!(first) }.to raise_error(Payroll::CalendarPeriodPublisher::ConflictError, /settlement change/)
    end

    it "refuses once a later period is locked" do
      first = lock_now!
      later_dates = next_dates
      PayrollBatch.create!(
        public_id: "AIRE-NEXT-#{SecureRandom.hex(4)}", start_date: later_dates.fetch(:start_date), end_date: later_dates.fetch(:end_date),
        cutoff_at: Time.current, finalized_at: Time.current, checksum: "b" * 64, schema_version: "2.0",
        payload: {}, summary: {}, issues: {}
      )

      expect { reopen!(first) }.to raise_error(Payroll::CalendarPeriodPublisher::ConflictError, /later pay period is already locked/)
    end

    it "refuses a reopen for a batch the period no longer has, and a period that is not locked" do
      expect { reopen!(PayrollBatch.new(public_id: "AIRE-PAY-NOT-LOCKED")) }
        .to raise_error(Payroll::CalendarPeriodPublisher::ConflictError, /cutoff|not locked/)

      first = lock_now!
      expect { reopen!(PayrollBatch.new(public_id: "AIRE-PAY-OTHER")) }
        .to raise_error(Payroll::CalendarPeriodPublisher::ConflictError, /locked as batch #{first.public_id}/)
    end

    it "requires a reopen to name the batch it replaces" do
      lock_now!
      publication = reopen_publication(period.payroll_batch)
      publication[:cutoff_override].delete(:supersedes_payroll_batch_id)

      expect { Payroll::CalendarPeriodPublisher.new(publication).call }.to raise_error(ArgumentError, /must name the payroll batch/)
    end
  end

  describe "replays and races" do
    let!(:approved) { clocked_entry(2) }

    it "replays the same reopen without superseding twice, and never resurrects the old batch" do
      first = lock_now!
      publication = reopen_publication(first)
      Payroll::CalendarPeriodPublisher.new(publication).call
      result = Payroll::CalendarPeriodPublisher.new(publication).call

      expect(result.idempotent).to be(true)
      expect(PayrollBatchSupersession.where(payroll_batch: first).count).to eq(1)

      second = finalize_at_new_cutoff!
      expect(Payroll::CalendarPeriodPublisher.new(publication).call.idempotent).to be(true)
      expect(period.reload.payroll_batch).to eq(second)

      # A second, different reopen naming the superseded batch is refused.
      expect { reopen!(first, version: 4) }
        .to raise_error(Payroll::CalendarPeriodPublisher::ConflictError, /locked as batch #{second.public_id}/)

      # Re-running the finalizer reuses the new batch.
      travel_to(new_cutoff + 2.minutes) { Payroll::ScheduledCutoffFinalizer.call_due }
      expect(period.reload.payroll_batch).to eq(second)
      expect(period.payroll_outbox_events.count).to eq(2)

      # The database refuses to attach the superseded batch again, and refuses receipts for it.
      expect do
        PayrollCalendarPeriod.transaction(requires_new: true) { period.update_columns(payroll_batch_id: first.id) }
      end.to raise_error(ActiveRecord::StatementInvalid, /superseded payroll batch cannot be attached/)
      expect do
        PayrollBatchProcessingEvent.transaction(requires_new: true) do
          first.payroll_batch_processing_events.create!(event_id: SecureRandom.uuid, status: "imported",
            external_system: "cornerstone_payroll", occurred_at: Time.current)
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /superseded by a lock reopen/)
      expect { PayrollBatchSupersession.where(payroll_batch: first).delete_all }.to raise_error(ActiveRecord::StatementInvalid, /append-only/)
    end

    it "refuses a reopen that arrives before AIRE finishes locking" do
      locked_at = (PayrollClockHelpers.database_clock + 1.second).change(usec: 0)
      PayrollClockHelpers.wait_for_database_cutoff(locked_at)
      @lock_publication = override_publication(base, cutoff_at: locked_at, action: "lock_now")
      Payroll::CalendarPeriodPublisher.new(@lock_publication).call
      # Cutoff passed, finalizer has not committed yet.
      expect { reopen!(PayrollBatch.new(public_id: "AIRE-PAY-IN-FLIGHT")) }
        .to raise_error(Payroll::CalendarPeriodPublisher::ConflictError, /cutoff|not locked/)
      expect(period.reload.status).to eq("scheduled")
      expect(PayrollBatchSupersession.count).to eq(0)
    end

    it "takes the batch lock after the period row, and answers busy while a finalizer or claim holds it" do
      # Lock the period without the finalizer, whose advisory lock would stay
      # held by this test's own transaction.
      locked_at = Time.iso8601(base.fetch(:cutoff_at))
      first = PayrollBatch.create!(
        public_id: "AIRE-PAY-RACE-#{SecureRandom.hex(4)}", start_date: period.start_date, end_date: period.end_date,
        cutoff_at: locked_at, finalized_at: locked_at, checksum: "d" * 64, schema_version: "2.0",
        payload: {}, summary: {}, issues: {}
      )
      period.update_columns(status: "finalized", payroll_batch_id: first.id, finalized_at: locked_at)
      stub_const("Payroll::LockReopen::LOCK_TIMEOUT", "300ms")
      config = ActiveRecord::Base.connection_db_config.configuration_hash
      other = PG.connect(host: config[:host], port: config[:port], user: config[:username], password: config[:password],
                         dbname: config.fetch(:database))
      begin
        other.exec("BEGIN")
        other.exec("SELECT pg_advisory_xact_lock(#{Payroll::BatchFinalizer::ADVISORY_LOCK_KEY})")

        expect { reopen!(first, cutoff_at: locked_at + 1.hour, version: 2) }.to raise_error(Payroll::CalendarPeriodPublisher::BusyError)
        expect(first.reload).not_to be_superseded
        expect(period.reload.status).to eq("finalized")
      ensure
        other.exec("ROLLBACK")
        other.close
      end
    end

    it "lets the period's new lock finalize only after the reopen committed" do
      first = lock_now!
      reopen!(first)

      # Immediately after the reopen the period is scheduled with a future
      # cutoff, so the finalizer has nothing due.
      expect(Payroll::ScheduledCutoffFinalizer.call_due.map { |result| result[:period_id] }).not_to include(period.id)
      expect(period.reload.payroll_batch).to be_nil
    end
  end

  describe "after a reopen" do
    let!(:approved) { clocked_entry(2) }
    let(:next_period) { PayrollCalendarPeriod.find_by!(external_pay_period_id: next_external_id) }

    it "never sends the old batch's undelivered finalized event, even from a send already in flight" do
      first = lock_now!
      event = period.payroll_outbox_events.sole
      expect(event.delivery_status).to eq("pending")

      reopen!(first)

      expect(event.reload).to have_attributes(delivery_status: "superseded", next_delivery_attempt_at: nil)
      expect(PayrollOutboxEvent.due_at(1.day.from_now)).not_to include(event)
      dispatcher = Payroll::OutboxDispatcher.new(event_id: event.id)
      expect(dispatcher.send(:claim_event!)).to include(status: "superseded")
      # A send that started before the reopen and then succeeds can't mark it delivered.
      expect(dispatcher.send(:record_delivery!, 202)).to include(status: "superseded")
      dispatcher.send(:record_failure!, StandardError.new("timeout"))
      expect(event.reload.delivery_status).to eq("superseded")
    end

    it "numbers a manually processed batch for reopened dates after the batch it replaced" do
      first = lock_now!
      reopen!(first)
      finalizer = Payroll::BatchFinalizer.allocate
      finalizer.instance_variable_set(:@start_date, dates.fetch(:start_date))
      finalizer.instance_variable_set(:@end_date, dates.fetch(:end_date))
      finalizer.instance_variable_set(:@manual_processing, true)
      expect(finalizer.send(:reopen_generation)).to eq(1)
    end

    it "turns the database's reopen guard into a finalization refusal, not a server error" do
      first = lock_now!
      reopen!(first)
      allow_any_instance_of(Payroll::BatchFinalizer).to receive(:reopen_generation).and_return(0)
      travel_to(new_cutoff + 1.minute) do
        finalizer = Payroll::BatchFinalizer.new(start_date: dates.fetch(:start_date), end_date: dates.fetch(:end_date),
          actor: nil, automated_cutoff: true, cutoff_at: new_cutoff.iso8601, calendar_period: period.reload,
          calendar_authorization: Payroll::ScheduledCutoffFinalizer.const_get(:BATCH_AUTHORIZATION, false))
        expect { finalizer.call }
          .to raise_error(Payroll::BatchFinalizer::FinalizationError, /changed while this batch was being finalized/)
      end
    end

    it "doesn't flag the replaced batch's superseded event as a stuck delivery" do
      first = lock_now!
      reopen!(first)
      expect(period.payroll_outbox_events.pluck(:delivery_status)).to eq([ "superseded" ])
      travel_to(1.hour.from_now) do
        expect(Payroll::PeriodHandoffState.new(period.reload).as_json[:delivery]).to be_nil
      end
    end

    it "answers busy, not a server error, when the batch row stays locked" do
      first = lock_now!
      allow(PayrollBatch).to receive(:lock).and_raise(ActiveRecord::LockWaitTimeout)
      expect { reopen!(first) }.to raise_error(Payroll::CalendarPeriodPublisher::BusyError)
    end

    it "keeps a reopened period's dates while its replaced batch still covers them" do
      first = lock_now!
      reopen!(first)
      moved = override_publication(base, cutoff_at: new_cutoff + 1.hour, version: 4,
        end_date: (dates.fetch(:end_date) - 1).iso8601)
      expect { Payroll::CalendarPeriodPublisher.new(moved).call }
        .to raise_error(Payroll::CalendarPeriodPublisher::ConflictError, /keeps its dates/)
      expect(period.reload.end_date).to eq(dates.fetch(:end_date))
    end

    it "answers busy when a lock conflict hits after the batch lock" do
      first = lock_now!
      allow_any_instance_of(described_class).to receive(:reopen_settlement_cases!).and_raise(ActiveRecord::Deadlocked)
      expect { reopen!(first) }.to raise_error(Payroll::CalendarPeriodPublisher::BusyError)
      allow_any_instance_of(described_class).to receive(:reopen_settlement_cases!).and_call_original
      allow_any_instance_of(described_class).to receive(:supersede_undelivered_events!).and_raise(ActiveRecord::LockWaitTimeout)
      expect { reopen!(first) }.to raise_error(Payroll::CalendarPeriodPublisher::BusyError)
      expect(first.reload).not_to be_superseded
    end

    it "re-arms a later failed period an operator retried while it waits on the reopened one" do
      first = lock_now!
      reopen!(first)
      later_due = next_period.cutoff_at + 1.minute
      PayrollCalendarPeriod.where(id: next_period.id).update_all(status: "failed", finalization_attempts: 2,
        next_finalization_attempt_at: nil, last_finalization_error: "Source ledger was busy")

      result = travel_to(later_due) do
        Payroll::ScheduledCutoffFinalizer.new(period_id: next_period.id, now: later_due, force_retry: true).call
      end
      expect(result).to include(status: "waiting")
      expect(next_period.reload).to have_attributes(status: "failed", finalization_attempts: 2)
      expect(next_period.next_finalization_attempt_at).to be > later_due

      finalize_at_new_cutoff!
      sweep_at = [ next_period.next_finalization_attempt_at, later_due ].max + 1.second
      expect(PayrollCalendarPeriod.due_at(sweep_at)).to include(next_period)
      travel_to(sweep_at) { Payroll::ScheduledCutoffFinalizer.call_due(now: sweep_at) }
      expect(next_period.reload.status).to eq("finalized")
    end

    it "never sends an event a worker claimed before the reopen committed" do
      first = lock_now!
      event = period.payroll_outbox_events.sole

      # A worker claimed the event, then the reopen committed, then the worker resumed.
      client = double("client")
      expect(client).not_to receive(:call)
      event.update_columns(next_delivery_attempt_at: 1.minute.ago)
      dispatcher = Payroll::OutboxDispatcher.new(event_id: event.id, client: client)
      claimed = dispatcher.send(:claim_event!)
      expect(claimed).to be_a(PayrollOutboxEvent)
      reopen!(first)
      allow(dispatcher).to receive(:claim_event!).and_return(claimed)
      expect(dispatcher.call).to include(status: "superseded")
      expect(event.reload.delivery_status).to eq("superseded")
    end

    it "holds the send lock for a finalized batch of an ended period, without writing the activation ledger" do
      lock_now!
      event = period.payroll_outbox_events.sole
      dispatcher = Payroll::OutboxDispatcher.new(event_id: event.id)
      expect(dispatcher.send(:post_boundary_possible?, event)).to be(false)
      held = nil
      dispatcher.send(:with_send_lock, event) do |connection|
        held = connection.select_value(<<~SQL.squish)
          SELECT EXISTS (SELECT 1 FROM pg_locks WHERE pid = pg_backend_pid() AND locktype = 'advisory'
            AND mode = 'ShareLock' AND objid = #{Payroll::PeriodOwnershipFence::SEND_LOCK_KEY})
        SQL
      end
      expect(held).to be(true)
    end

    it "keeps later periods waiting until the reopened period locks again, then lets them lock in order" do
      first = lock_now!
      reopen!(first)
      later_due = next_period.cutoff_at + 1.minute

      result = travel_to(later_due) { Payroll::ScheduledCutoffFinalizer.new(period_id: next_period.id, now: later_due).call }
      expect(result).to include(status: "waiting")
      expect(next_period.reload).to have_attributes(status: "scheduled", payroll_batch_id: nil, finalization_attempts: 0)

      second = finalize_at_new_cutoff!
      expect(second.public_id).not_to eq(first.public_id)
      result = travel_to(later_due) { Payroll::ScheduledCutoffFinalizer.new(period_id: next_period.id, now: later_due).call }
      expect(result).to include(status: "finalized")
    end

    it "enforces at most two reopens per period, in AIRE and in the database" do
      first = lock_now!
      reopen!(first)
      second = finalize_at_new_cutoff!
      @lock_publication = reopen_publication(first)
      reopen!(second, cutoff_at: new_cutoff + 1.hour, version: 4)
      third = travel_to(new_cutoff + 1.hour + 1.minute) { Payroll::ScheduledCutoffFinalizer.call_due && period.reload.payroll_batch }
      expect(third).to be_present
      expect(period.payroll_batch_supersessions.count).to eq(2)

      expect { reopen!(third, cutoff_at: new_cutoff + 2.hours, version: 5) }
        .to raise_error(Payroll::CalendarPeriodPublisher::ConflictError, /already reopened 2 times/)
      expect do
        PayrollBatchSupersession.create!(payroll_batch: third, payroll_calendar_period: period, reopen_id: SecureRandom.uuid,
          publication_id: SecureRandom.uuid, schedule_version: 9, reason: "Forced third reopen", set_by: { "name" => "Test" },
          previous_cutoff_at: new_cutoff + 1.hour, new_cutoff_at: new_cutoff + 3.hours, superseded_at: Time.current)
      end.to raise_error(ActiveRecord::StatementInvalid, /already reopened twice/)
    end

    it "drops pending-overtime evidence from the replaced batch and names the new batch after the re-lock" do
      start = dates.fetch(:start_date)
      sunday = (start..start + 6).find(&:sunday?)
      admin = create(:user, :admin)
      manual = lambda do |date, hours|
        create(:time_entry, user: employee, time_category: category, work_date: date,
          start_time: work_time(date, 8), end_time: work_time(date, 8) + hours.hours, hours: hours,
          entry_method: "manual", status: "completed", approval_status: "approved", approved_by: admin,
          approved_at: 2.days.ago, overtime_status: "none", created_at: 2.days.ago, updated_at: 2.days.ago)
      end
      (1..5).each { |offset| manual.call(sunday + offset, 8) }
      # Wholly overtime: no regular hours left in the workweek, so no baseline rows.
      held = manual.call(sunday + 6, 2)
      evidence = ->(entry) { Payroll::HistoricalOvertimeHoldEvidence.new(entries: [ entry ]).call(entry.reload) }

      first = lock_now!
      expect(PayrollBatchEntry.where(payroll_batch: first, source_time_entry_id: held.id)).not_to exist
      expect(first.payroll_batch_exclusions.find_by!(source_time_entry_id: held.id).reason).to eq("pending_overtime")
      expect(evidence.call(held)).to include(batch_id: first.public_id)

      reopen!(first)
      expect(evidence.call(held)).to be_nil

      second = finalize_at_new_cutoff!
      expect(second.payroll_batch_exclusions.find_by!(source_time_entry_id: held.id).reason).to eq("pending_overtime")
      expect(evidence.call(held)).to include(batch_id: second.public_id, represented_regular_hours: "0.0")
    end

    describe "settlement cases racing the reopen" do
      let!(:pending) { pending_manual_entry(4) }

      it "never opens a case on the replaced batch from the capture job or reconciliation that read the period first" do
        first = lock_now!
        stale = PayrollCalendarPeriod.includes(:payroll_batch).find(period.id)
        late = clocked_entry(5)
        late.update_columns(created_at: 1.minute.from_now, updated_at: 1.minute.from_now)
        reopen!(first)
        cases_before = PayrollSettlementCase.count

        # The capture job resumes with the period it read before the reopen.
        allow(Payroll::SettlementCaseCoordinator).to receive(:relevant_periods_for).and_return([ stale ])
        Payroll::SettlementCaseCoordinator.record_entry!(late.reload)
        # Reconciliation resumes with the same stale period.
        allow(Payroll::SettlementCaseCoordinator).to receive(:reconciliation_scope)
          .and_return(PayrollCalendarPeriod.where(id: period.id))
        Payroll::SettlementCaseCoordinator.sync_finalized_periods!

        expect(PayrollSettlementCase.count).to eq(cases_before)
        expect(PayrollSettlementCase.active.where(origin_payroll_batch: first)).to be_empty
        expect(PayrollSettlementReconciliation.where(payroll_calendar_period: period)).to be_empty
        expect do
          PayrollSettlementCase.create!(source_time_entry_id: late.id, source_time_entry_version: late.lock_version,
            source_user_id: late.user_id, origin_payroll_batch: first, origin_reason: "created_after_cutoff",
            original_work_date: late.work_date, held_total_hours: 8, action_due_on: period.pay_date, source_snapshot: {})
        end.to raise_error(ActiveRecord::StatementInvalid, /superseded by a lock reopen/)
      end

      it "treats a person's routing as a settlement change even when its reason copies AIRE's own" do
        first = lock_now!
        held = PayrollSettlementCase.find_by!(origin_payroll_batch: first, source_time_entry_id: pending.id)
        Payroll::SettlementCaseRouter.new(settlement_case: held, destination_kind: "regular",
          target_external_pay_period_id: next_external_id, action_due_on: next_period.pay_date.iso8601,
          assigned_to_id: nil, reason: "Next published regular payroll", actor: create(:user, :admin)).call
        expect(held.payroll_settlement_case_events.reorder(:id).last.metadata).to include("routing_source" => "manual")

        expect { reopen!(first) }.to raise_error(Payroll::CalendarPeriodPublisher::ConflictError, /settlement change/)
      end

      it "still reopens over AIRE's own routing" do
        first = lock_now!
        held = PayrollSettlementCase.find_by!(origin_payroll_batch: first, source_time_entry_id: pending.id)
        expect(held.payroll_settlement_case_events.reorder(:id).last.metadata).to include("routing_source" => "automatic")

        expect { reopen!(first) }.not_to raise_error
      end
    end
  end
end
