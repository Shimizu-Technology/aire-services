# frozen_string_literal: true

require "rails_helper"
require_relative "../../support/payroll_cutoff_override_helpers"

# Settlement cases racing a lock reopen, on real separate connections: the
# capture job or reconciliation loads the finalized period and batch, pauses
# before it inserts, a reopen commits on another connection, and the worker
# resumes. No active case may be left on the replaced batch.
RSpec.describe "Lock reopen versus settlement case capture" do
  include ActiveSupport::Testing::TimeHelpers
  include PayrollCutoffOverrideHelpers

  # Threads need committed rows; the around hook removes them again.
  self.use_transactional_tests = false

  let(:guam) { ActiveSupport::TimeZone["Pacific/Guam"] }
  let(:dates) { ended_period_dates }
  let(:base) { policy_publication(dates) }
  let(:employee) { create(:user, :employee, first_name: "Ana", last_name: "Race") }
  let(:category) { create(:time_category, name: "Operations") }
  let(:next_external_id) { "6c6f636b-0000-4000-8000-0000000000f3" }
  let(:next_dates) do
    start_date = dates.fetch(:end_date) + 1
    end_date = start_date.day == 1 ? start_date.change(day: 15) : start_date.end_of_month
    { start_date: start_date, end_date: end_date, pay_date: end_date + 10 }
  end
  let(:period) { PayrollCalendarPeriod.find_by!(external_pay_period_id: base.fetch(:external_pay_period_id)) }
  let(:new_cutoff) { Time.iso8601(base.fetch(:cutoff_at)) }
  let(:wait) { 15 }

  around do |example|
    marks = table_marks
    example.run
  ensure
    travel_back
    remove_rows_since!(marks)
  end

  # Every table's rows before the example: the highest integer id, or the ids.
  def table_marks
    connection = ActiveRecord::Base.connection
    (connection.tables - %w[schema_migrations ar_internal_metadata]).index_with do |table|
      id = connection.columns(table).find { |column| column.name == "id" }
      next unless id

      if id.type == :integer
        { max: connection.select_value("SELECT max(id) FROM #{connection.quote_table_name(table)}") }
      else
        { ids: connection.select_values("SELECT id::text FROM #{connection.quote_table_name(table)}") }
      end
    end
  end

  # Test teardown on this private test database only: the append-only guards
  # are triggers, which replica mode skips for this transaction alone.
  def remove_rows_since!(marks)
    raise "test teardown only" unless Rails.env.test?

    ActiveRecord::Base.transaction do
      connection = ActiveRecord::Base.connection
      raise "wrong test database" unless connection.select_value("SELECT current_database()") == ApplicationRecord.connection_db_config.database

      connection.execute("SET LOCAL session_replication_role = replica")
      marks.each do |table, mark|
        next unless mark

        quoted = connection.quote_table_name(table)
        if mark.key?(:max)
          connection.execute("DELETE FROM #{quoted} WHERE id > #{Integer(mark[:max] || 0)}")
        elsif mark[:ids].empty?
          connection.execute("DELETE FROM #{quoted}")
        else
          connection.execute("DELETE FROM #{quoted} WHERE id::text NOT IN (#{mark[:ids].map { |id| connection.quote(id) }.join(', ')})")
        end
      end
    end
  end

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

  def lock_now!
    locked_at = (PayrollClockHelpers.database_clock + 1.second).change(usec: 0)
    PayrollClockHelpers.wait_for_database_cutoff(locked_at)
    @lock_publication = override_publication(base, cutoff_at: locked_at, action: "lock_now")
    Payroll::CalendarPeriodPublisher.new(@lock_publication).call
    travel_to(locked_at + 1.minute) { Payroll::ScheduledCutoffFinalizer.call_due }
    period.reload.payroll_batch
  end

  def reopen!(batch)
    publication = override_publication(base, cutoff_at: new_cutoff, action: "reopen", version: 3,
      reason: "Give managers more time to approve")
    publication[:cutoff_override][:supersedes_payroll_batch_id] = batch.public_id
    publication[:cutoff_override][:previous_cutoff_at] = @lock_publication.fetch(:cutoff_at)
    Payroll::CalendarPeriodPublisher.new(publication).call
  end

  # Runs the worker on its own connection; it stops where `pause` says and
  # resumes when the test releases it.
  def worker(paused, release)
    Thread.new do
      Thread.current[:reopen_race_worker] = true
      ActiveRecord::Base.connection_pool.with_connection { yield }
      :done
    rescue StandardError => e
      e
    ensure
      paused << :finished
    end.tap { |thread| thread.report_on_exception = false }
  end

  def wait_for(queue, expected)
    value = queue.pop(timeout: wait)
    raise "worker did not reach #{expected}: #{value.inspect}" unless value == expected
  end

  def finish(thread)
    result = thread.join(wait)&.value
    raise "worker did not finish" unless result
    raise result if result.is_a?(Exception)

    result
  end

  def waiting_on_lock?(connection_pid)
    ActiveRecord::Base.connection.select_value(
      "SELECT EXISTS (SELECT 1 FROM pg_locks WHERE pid = #{Integer(connection_pid)} AND NOT granted)"
    )
  end

  let!(:pending) do
    work_date = dates.fetch(:start_date) + 4
    create(:time_entry, user: employee, time_category: category, work_date: work_date,
      start_time: work_time(work_date, 9), end_time: work_time(work_date, 13),
      entry_method: "manual", approval_status: "pending", overtime_status: "none",
      created_at: 2.days.ago, updated_at: 2.days.ago)
  end

  before do
    configure_lock_rollout!(dates)
    Payroll::CalendarPeriodPublisher.new(base).call
    Payroll::CalendarPeriodPublisher.new(policy_publication(next_dates, external_id: next_external_id)).call
    clocked_entry(2)
  end

  def late_entry!
    late = clocked_entry(5)
    late.update_columns(created_at: 1.minute.from_now, updated_at: 1.minute.from_now)
    late.reload
  end

  def active_cases_on(batch)
    PayrollSettlementCase.active.where(origin_payroll_batch_id: batch.id)
  end

  describe "the capture job" do
    it "skips the replaced batch when a reopen commits after it loaded the period" do
      first = lock_now!
      late = late_entry!
      paused = Queue.new
      release = Queue.new
      allow(Payroll::SettlementCaseCoordinator).to receive(:create_case!).and_wrap_original do |original, **options|
        if Thread.current[:reopen_race_worker]
          paused << :before_insert
          release.pop(timeout: wait)
        end
        original.call(**options)
      end
      thread = worker(paused, release) { Payroll::SettlementCaseCoordinator.record_entry!(TimeEntry.find(late.id)) }

      wait_for(paused, :before_insert)
      reopen!(first) # commits on this connection while the worker holds the stale period
      expect(first.reload).to be_superseded
      release << :go
      finish(thread)

      expect(active_cases_on(first).where(source_time_entry_id: late.id)).to be_empty
      expect(active_cases_on(first)).to be_empty
    end

    it "makes a reopen wait for a capture holding the batch, then closes the case it opened" do
      first = lock_now!
      late = late_entry!
      paused = Queue.new
      release = Queue.new
      worker_pid = Concurrent::AtomicReference.new
      allow(Payroll::SettlementCaseCoordinator).to receive(:live_origin_batch?).and_wrap_original do |original, batch|
        live = original.call(batch)
        if Thread.current[:reopen_race_worker]
          worker_pid.set(ActiveRecord::Base.connection.select_value("SELECT pg_backend_pid()"))
          paused << :holding_batch
          release.pop(timeout: wait)
        end
        live
      end
      thread = worker(paused, release) { Payroll::SettlementCaseCoordinator.record_entry!(TimeEntry.find(late.id)) }
      wait_for(paused, :holding_batch)

      reopener = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          Thread.current[:pid] = ActiveRecord::Base.connection.select_value("SELECT pg_backend_pid()")
          reopen!(first)
        end
        :reopened
      rescue StandardError => e
        e
      end
      reopener.report_on_exception = false
      deadline = Time.now + wait
      blocked = false
      until blocked || !reopener.alive? || Time.now > deadline
        blocked = reopener[:pid].present? && waiting_on_lock?(reopener[:pid])
        sleep 0.05 unless blocked
      end
      # The reopen must be seen waiting on the batch row the capture holds FOR SHARE.
      expect(blocked).to be(true), "the reopen never waited on the capture's lock (alive: #{reopener.alive?})"
      release << :go
      finish(thread)
      expect(reopener.join(wait)&.value).to eq(:reopened)

      expect(first.reload).to be_superseded
      expect(active_cases_on(first)).to be_empty
    end
  end

  describe "reconciliation" do
    def pause_after_loading_period!(paused, release, before:)
      loaded = false
      listener = Object.new
      listener.define_singleton_method(:start) do |_name, _id, payload|
        next unless Thread.current[:reopen_race_worker]

        sql = payload[:sql].to_s
        loaded ||= sql.include?("payroll_settlement_reconciliations") && sql.include?("payroll_calendar_periods")
        next unless loaded && sql.include?(before)

        loaded = false
        paused << :period_loaded
        release.pop(timeout: 15)
      end
      listener.define_singleton_method(:finish) { |*| nil }
      ActiveSupport::Notifications.subscribe("sql.active_record", listener)
    end

    it "skips the replaced batch when a reopen commits after it loaded the period" do
      first = lock_now!
      late = late_entry!
      paused = Queue.new
      release = Queue.new
      subscription = pause_after_loading_period!(paused, release,
        before: "pg_advisory_xact_lock(#{Payroll::BatchFinalizer::ADVISORY_LOCK_KEY})")
      thread = worker(paused, release) { Payroll::SettlementCaseCoordinator.sync_finalized_periods! }

      wait_for(paused, :period_loaded)
      reopen!(first)
      expect(first.reload).to be_superseded
      release << :go
      finish(thread)

      expect(active_cases_on(first).where(source_time_entry_id: late.id)).to be_empty
      expect(active_cases_on(first)).to be_empty
      expect(PayrollSettlementReconciliation.where(payroll_calendar_period_id: period.id)).to be_empty
    ensure
      ActiveSupport::Notifications.unsubscribe(subscription) if subscription
    end

    it "keeps a reopen out while it reconciles the period, so the reopen retries and closes what it opened" do
      first = lock_now!
      late = late_entry!
      paused = Queue.new
      release = Queue.new
      allow(Payroll::SettlementCaseCoordinator).to receive(:record_post_cutoff_entries!).and_wrap_original do |original, reconciled|
        original.call(reconciled)
        if Thread.current[:reopen_race_worker]
          paused << :cases_recorded
          release.pop(timeout: wait)
        end
      end
      thread = worker(paused, release) { Payroll::SettlementCaseCoordinator.sync_finalized_periods! }
      wait_for(paused, :cases_recorded)

      # The worker holds the batch advisory lock; the reopen gives up as busy (503, retried).
      expect { reopen!(first) }.to raise_error(Payroll::CalendarPeriodPublisher::BusyError)
      expect(first.reload).not_to be_superseded
      release << :go
      finish(thread)
      expect(PayrollSettlementCase.where(origin_payroll_batch_id: first.id, source_time_entry_id: late.id)).to exist

      reopen!(first) # the retry
      expect(first.reload).to be_superseded
      expect(active_cases_on(first)).to be_empty
    end
  end

  describe "the outbox send lock" do
    it "answers busy while a finalized batch is being sent, and reopens once the send ends" do
      first = lock_now!
      holder_ready = Queue.new
      release = Queue.new
      holder = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do |connection|
          connection.execute("SELECT pg_advisory_lock_shared(#{Payroll::PeriodOwnershipFence::SEND_LOCK_KEY})")
          holder_ready << true
          release.pop(timeout: wait)
          connection.execute("SELECT pg_advisory_unlock_shared(#{Payroll::PeriodOwnershipFence::SEND_LOCK_KEY})")
        end
      end
      holder_ready.pop(timeout: wait)

      expect { reopen!(first) }.to raise_error(Payroll::CalendarPeriodPublisher::BusyError, /being sent/)
      expect(first.reload).not_to be_superseded
      release << true
      holder.join(wait)

      reopen!(first)
      expect(first.reload).to be_superseded
      expect(period.payroll_outbox_events.where(delivery_status: %w[pending failed])).to be_empty
    end
  end
end
