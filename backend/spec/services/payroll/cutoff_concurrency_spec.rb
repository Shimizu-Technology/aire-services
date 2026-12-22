# frozen_string_literal: true

require "rails_helper"
require "timeout"
require_relative "../../support/payroll_clock_helpers"

RSpec.describe "Payroll cutoff concurrency" do
  include ActiveSupport::Testing::TimeHelpers
  include PayrollClockHelpers

  self.use_transactional_tests = false

  before do
    # Keep these pre-rollout scheduler races on their original scheduled policy.
    allow(PayrollLockRollout).to receive(:installation).and_return(
      PayrollLockRollout.new(cutoff_enforcement_starts_on: "1900-01-01"))
  end

  after do
    connection = ActiveRecord::Base.connection
    connection.execute("ALTER TABLE payroll_settlement_case_events DISABLE TRIGGER payroll_settlement_case_events_prevent_truncate")
    begin
      connection.execute("ALTER TABLE payroll_payment_attestations DISABLE TRIGGER payroll_payment_attestation_history_prevent_truncate")
      %w[payroll_manual_allocations payroll_manual_allocation_revisions payroll_manual_allocation_events payroll_time_entry_revisions payroll_integration_commands payroll_payment_attestation_events payroll_late_hours_retirements payroll_batch_supersessions].each do |table|
        connection.execute("ALTER TABLE #{table} DISABLE TRIGGER #{table}_prevent_truncate")
      end
      connection.execute("ALTER TABLE payroll_obligation_corrections DISABLE TRIGGER payroll_obligation_corrections_prevent_truncate")
      connection.execute(<<~SQL)
        TRUNCATE TABLE
          payroll_settlement_case_events,
          payroll_settlement_cases,
          payroll_manual_allocation_revisions,
          payroll_manual_allocation_events,
          payroll_manual_allocations,
          payroll_time_entry_revisions,
          payroll_integration_commands,
          time_entry_breaks,
          time_entries,
          payroll_outbox_events,
          payroll_calendar_period_revisions,
          payroll_calendar_periods,
          payroll_entry_processing_events,
          payroll_batch_processing_events,
          payroll_batch_exclusions,
          payroll_batch_entries,
          payroll_batches,
          audit_logs
        RESTART IDENTITY CASCADE
      SQL
      # Batch payloads create the installation identity on first use. Committed
      # here, it would leak into specs that expect to create it themselves.
      Setting.where(key: Payroll::IntegrationProfile::SOURCE_INSTANCE_SETTING_KEY).delete_all
      User.where(id: @reservation_race_user_ids).delete_all if @reservation_race_user_ids
      TimeCategory.where(id: @reservation_race_category_id).delete_all if @reservation_race_category_id
    ensure
      connection.execute("ALTER TABLE payroll_payment_attestations ENABLE TRIGGER payroll_payment_attestation_history_prevent_truncate")
      %w[payroll_manual_allocations payroll_manual_allocation_revisions payroll_manual_allocation_events payroll_time_entry_revisions payroll_integration_commands payroll_payment_attestation_events payroll_late_hours_retirements payroll_batch_supersessions].each do |table|
        connection.execute("ALTER TABLE #{table} ENABLE TRIGGER #{table}_prevent_truncate")
      end
      begin
        connection.execute("ALTER TABLE payroll_obligation_corrections ENABLE TRIGGER payroll_obligation_corrections_prevent_truncate")
      ensure
        connection.execute("ALTER TABLE payroll_settlement_case_events ENABLE TRIGGER payroll_settlement_case_events_prevent_truncate")
      end
    end
  end

  def publication_attributes(cutoff: 1.day.from_now)
    {
      external_pay_period_id: "publication-finalization-race", start_date: "2026-10-01", end_date: "2026-10-15",
      pay_date: cutoff.in_time_zone("Pacific/Guam").to_date + 7.days, cutoff_at: cutoff.iso8601(6),
      time_zone: "Pacific/Guam", cutoff_days_before: 7, schedule_version: 1, publication_id: SecureRandom.uuid
    }
  end

  def queue_pop(queue)
    Timeout.timeout(10) { queue.pop }
  end

  def database_worker(pids, &work)
    Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |connection|
        pids << connection.select_value("SELECT pg_backend_pid()").to_i
        work.call
      rescue StandardError => e
        e
      end
    end
  end

  def wait_for_blocker(waiter_pid, blocker_pid)
    Timeout.timeout(5) do
      loop do
        blocked = ActiveRecord::Base.connection.select_value(
          "SELECT #{blocker_pid} = ANY(pg_blocking_pids(#{waiter_pid}))"
        )
        break if blocked
        Thread.pass
      end
    end
  end

  it "makes a manual finalizer wait for publication, then rejects the competing batch" do
    attributes = publication_attributes
    entered = Queue.new
    release = Queue.new
    publisher_pids = Queue.new
    finalizer_pids = Queue.new
    publisher_service = Payroll::CalendarPeriodPublisher.new(attributes)
    allow(publisher_service).to receive(:record_revision!).and_wrap_original do |original, period|
      entered << true
      queue_pop(release)
      original.call(period)
    end
    publisher = database_worker(publisher_pids) { publisher_service.call }
    publisher_pid = queue_pop(publisher_pids)
    queue_pop(entered)
    finalizer = database_worker(finalizer_pids) do
      Payroll::BatchFinalizer.new(start_date: attributes[:start_date], end_date: attributes[:end_date], actor: nil).call
    end
    wait_for_blocker(queue_pop(finalizer_pids), publisher_pid)
    release << true
    expect(publisher.value).to be_a(Payroll::CalendarPeriodPublisher::Result)
    expect(finalizer.value).to be_a(Payroll::BatchFinalizer::FinalizationError)
    expect(PayrollCalendarPeriod.count).to eq(1)
    expect(PayrollBatch.count).to eq(0)
    expect(PayrollOutboxEvent.count).to eq(0)
  ensure
    release << true if defined?(release)
    publisher&.join
    finalizer&.join
  end

  it "makes publication wait for a manual finalizer, then rejects the frozen conflict" do
    attributes = publication_attributes
    entered = Queue.new
    release = Queue.new
    publisher_pids = Queue.new
    finalizer_pids = Queue.new
    service = Payroll::BatchFinalizer.new(start_date: attributes[:start_date], end_date: attributes[:end_date], actor: nil)
    allow(service).to receive(:lock_source_ledger!).and_wrap_original do |original|
      original.call
      entered << true
      queue_pop(release)
    end
    finalizer = database_worker(finalizer_pids) { service.call }
    finalizer_pid = queue_pop(finalizer_pids)
    queue_pop(entered)
    publisher = database_worker(publisher_pids) { Payroll::CalendarPeriodPublisher.new(attributes).call }
    wait_for_blocker(queue_pop(publisher_pids), finalizer_pid)
    release << true
    expect(finalizer.value).to be_a(PayrollBatch)
    expect(publisher.value).to be_a(Payroll::CalendarPeriodPublisher::ConflictError)
    expect(PayrollCalendarPeriod.count).to eq(0)
    expect(PayrollCalendarPeriodRevision.count).to eq(0)
    expect(PayrollBatch.count).to eq(1)
    expect(PayrollOutboxEvent.count).to eq(0)
  ensure
    release << true if defined?(release)
    publisher&.join
    finalizer&.join
  end

  it "does not invert publisher and scheduled-finalizer locks while a period row is held" do
    cutoff = 1.minute.ago
    attributes = publication_attributes(cutoff: cutoff)
    period = create(:payroll_calendar_period, attributes.except(:schema_version).merge(
      cutoff_at: cutoff, next_finalization_attempt_at: cutoff, request_checksum: "a" * 64))
    release = Queue.new
    locker_pids = Queue.new
    cutoff_pids = Queue.new
    publisher_pids = Queue.new
    locker = database_worker(locker_pids) do
      ActiveRecord::Base.transaction do
        ActiveRecord::Base.connection.execute("SELECT pg_advisory_xact_lock(#{Payroll::BatchFinalizer::ADVISORY_LOCK_KEY})")
        queue_pop(release)
      end
    end
    locker_pid = queue_pop(locker_pids)
    finalizer = database_worker(cutoff_pids) { Payroll::ScheduledCutoffFinalizer.new(period_id: period.id).call }
    finalizer_pid = queue_pop(cutoff_pids)
    wait_for_blocker(finalizer_pid, locker_pid)
    revised = attributes.merge(schedule_version: 2, publication_id: SecureRandom.uuid)
    publisher = database_worker(publisher_pids) do
      Payroll::CalendarPeriodPublisher.new(revised, now: cutoff - 1.hour).call
    end
    wait_for_blocker(queue_pop(publisher_pids), finalizer_pid)
    release << true
    expect(finalizer.value).to include(status: "finalized")
    expect(publisher.value).to be_a(Payroll::CalendarPeriodPublisher::ConflictError)
    expect(period.reload.status).to eq("finalized")
    expect(PayrollBatch.count).to eq(1)
    expect(PayrollOutboxEvent.count).to eq(1)
  ensure
    release << true if defined?(release)
    locker&.join
    finalizer&.join
    publisher&.join
  end

  it "turns concurrent publication retries into one retained revision" do
    attributes = {
      external_pay_period_id: "concurrent-calendar-period",
      start_date: "2026-10-01",
      end_date: "2026-10-15",
      pay_date: "2026-10-25",
      cutoff_at: "2026-10-18T17:00:00+10:00",
      time_zone: "Pacific/Guam",
      cutoff_days_before: 7,
      schedule_version: 1,
      publication_id: SecureRandom.uuid
    }
    now = Time.iso8601("2026-10-01T09:00:00+10:00")
    ready = Queue.new
    start = Queue.new
    workers = 2.times.map do
      Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          ready << true
          queue_pop(start)
          Payroll::CalendarPeriodPublisher.new(attributes, now: now).call
        end
      end
    end

    2.times { queue_pop(ready) }
    2.times { start << true }
    results = workers.map(&:value)

    expect(results.map(&:created)).to contain_exactly(true, false)
    expect(results.map(&:idempotent)).to contain_exactly(false, true)
    expect(PayrollCalendarPeriod.count).to eq(1)
    expect(PayrollCalendarPeriodRevision.count).to eq(1)
  end

  it "samples publication time after an advisory-lock wait crosses the cutoff" do
    cutoff = Time.iso8601("2026-10-03T17:00:00+10:00")
    attributes = {
      external_pay_period_id: "lock-wait-calendar-period",
      start_date: "2026-09-16",
      end_date: "2026-09-30",
      pay_date: "2026-10-10",
      cutoff_at: cutoff.in_time_zone("Pacific/Guam").iso8601(6),
      time_zone: "Pacific/Guam",
      cutoff_days_before: 7,
      schedule_version: 1,
      publication_id: SecureRandom.uuid
    }
    lock_ready = Queue.new
    release_lock = Queue.new
    outcome = Queue.new
    lock_released = false
    locker = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |connection|
        connection.execute("SELECT pg_advisory_lock(#{Payroll::CalendarPeriodPublisher::ADVISORY_LOCK_KEY})")
        lock_ready << true
        queue_pop(release_lock)
        connection.execute("SELECT pg_advisory_unlock(#{Payroll::CalendarPeriodPublisher::ADVISORY_LOCK_KEY})")
      end
    end

    queue_pop(lock_ready)
    travel_to(cutoff - 1.second)
    publisher = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        outcome << Payroll::CalendarPeriodPublisher.new(attributes).call
      rescue StandardError => e
        outcome << e
      end
    end
    Timeout.timeout(5) do
      loop do
        waiting = ActiveRecord::Base.connection.select_value(<<~SQL).to_i
          SELECT COUNT(*)
          FROM pg_locks
          WHERE locktype = 'advisory'
            AND objid = #{Payroll::CalendarPeriodPublisher::ADVISORY_LOCK_KEY}
            AND NOT granted
        SQL
        break if waiting.positive?

        Thread.pass
      end
    end

    travel_to(cutoff)
    release_lock << true
    lock_released = true
    result = queue_pop(outcome)

    expect(result).to be_a(ArgumentError)
    expect(result.message).to include("cutoff_at must be in the future when published")
    expect(PayrollCalendarPeriod).not_to exist
  ensure
    release_lock << true if defined?(release_lock) && !lock_released
    publisher&.join
    locker&.join
    travel_back
  end

  it "waits for finalization before an evidence command can read and claim source hours" do
    actor = create(:user, :admin)
    period = create(:payroll_calendar_period)
    lock_ready = Queue.new
    release_lock = Queue.new
    entered = Queue.new
    locker = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |connection|
        connection.transaction do
          connection.execute("SELECT pg_advisory_xact_lock(#{Payroll::BatchFinalizer::ADVISORY_LOCK_KEY})")
          lock_ready << true
          queue_pop(release_lock)
        end
      end
    end
    queue_pop(lock_ready)
    worker = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        Payroll::CockpitCommand.new(command_id: SecureRandom.uuid, action: "payroll_manual_allocation.commit",
                                    actor: actor, target: period, expected_version: period.lock_version, payload: {}).call do
          entered << true
          [ {}, :created, {} ]
        end
      end
    end
    Timeout.timeout(5) do
      loop do
        waiting = ActiveRecord::Base.connection.select_value(<<~SQL).to_i
          SELECT COUNT(*) FROM pg_locks
          WHERE locktype = 'advisory' AND objid = #{Payroll::BatchFinalizer::ADVISORY_LOCK_KEY} AND NOT granted
        SQL
        break if waiting.positive?

        Thread.pass
      end
    end
    expect(entered).to be_empty
    release_lock << true
    locker.join
    expect(worker.value.status).to eq(201)
    expect(queue_pop(entered)).to eq(true)
  ensure
    release_lock << true if defined?(release_lock)
    worker&.join
    locker&.join
    if actor
      connection = ActiveRecord::Base.connection
      connection.execute("ALTER TABLE payroll_integration_commands DISABLE TRIGGER payroll_integration_commands_append_only")
      begin
        PayrollIntegrationCommand.where(actor_id: actor.id).delete_all
      ensure
        connection.execute("ALTER TABLE payroll_integration_commands ENABLE TRIGGER payroll_integration_commands_append_only")
      end
      actor.delete
    end
  end

  it "creates one immutable batch and one outbox event under competing workers" do
    cutoff = 1.minute.ago
    pay_date = cutoff.in_time_zone("Pacific/Guam").to_date + 7
    start_date = pay_date.prev_month.beginning_of_month
    end_date = start_date + 14.days
    period = create(
      :payroll_calendar_period,
      external_pay_period_id: "concurrent-cutoff-period",
      start_date: start_date,
      end_date: end_date,
      pay_date: pay_date,
      cutoff_at: cutoff,
      next_finalization_attempt_at: cutoff
    )
    ready = Queue.new
    start = Queue.new
    workers = 2.times.map do
      Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          ready << true
          queue_pop(start)
          Payroll::ScheduledCutoffFinalizer.new(period_id: period.id).call
        end
      end
    end

    2.times { queue_pop(ready) }
    2.times { start << true }
    results = workers.map(&:value)

    expect(results.count { |result| result[:status] == "finalized" }).to be_between(1, 2)
    expect(results.map { |result| result[:status] }).to all(satisfy { |status| status.in?(%w[finalized skipped]) })
    expect(PayrollBatch.count).to eq(1)
    expect(PayrollOutboxEvent.count).to eq(1)
    expect(period.reload.payroll_batch).to eq(PayrollBatch.first)
  end
  [ :manual_first, :finalizer_first ].each do |order|
    it "never claims the same due obligation twice with #{order} lock acquisition" do
      actor = create(:user, :admin)
      employee = create(:user, :employee)
      @reservation_race_user_ids = [ actor.id, employee.id ]
      dates = payroll_calendar_at(database_clock)
      entry = create(:time_entry, user: employee, work_date: dates.fetch(:start_date) + 2.days,
        status: "completed", entry_method: "clock", approval_status: nil, overtime_status: "none")
      @reservation_race_category_id = entry.time_category_id
      period = create(:payroll_calendar_period, **payroll_calendar_at(capture_payroll_cutoff))
      recorder = Payroll::ManualAllocationRecorder.new(actor: actor)
      finalization = Payroll::ScheduledCutoffFinalizer.new(period_id: period.id)
      entered = Queue.new
      release = Queue.new
      first_pids = Queue.new
      second_pids = Queue.new
      manual_work = lambda do
        recorder.commit!(entry: TimeEntry.find(entry.id), source_user_uuid: employee.payroll_integration_uuid,
          regular_hours: 8, overtime_hours: 0, external_pay_period_id: "manual-race",
          external_payroll_item_id: SecureRandom.uuid, pay_date: database_clock.to_date.iso8601,
          reason: "Synthetic competing manual claim on due cutoff")
      end
      if order == :manual_first
        barrier_entered = false
        allow(recorder).to receive(:reject_pending_cutoff_claim!).and_wrap_original do |original, *args, **kwargs|
          unless barrier_entered
            barrier_entered = true
            entered << true
            queue_pop(release)
          end
          original.call(*args, **kwargs)
        end
        first = database_worker(first_pids, &manual_work)
        first_pid = queue_pop(first_pids)
        queue_pop(entered)
        second = database_worker(second_pids) { finalization.call }
      else
        allow_any_instance_of(Payroll::BatchFinalizer).to receive(:lock_source_ledger!).and_wrap_original do |original|
          original.call
          entered << true
          queue_pop(release)
        end
        first = database_worker(first_pids) { finalization.call }
        first_pid = queue_pop(first_pids)
        queue_pop(entered)
        second = database_worker(second_pids, &manual_work)
      end
      wait_for_blocker(queue_pop(second_pids), first_pid)
      release << true
      results = [ first.value, second.value ]
      expect(results.grep(Hash).count { |result| result[:status] == "finalized" }).to eq(1)
      expect(results.grep(Payroll::ManualAllocationRecorder::Error).one?).to be(true)
      expect(PayrollManualAllocation.count).to eq(0)
      expect(PayrollBatchEntry.where(source_time_entry_id: entry.id).sum(:total_hours)).to eq(8)
      expect(PayrollBatch.count).to eq(1)
    ensure
      release << true if release
      first&.join
      second&.join
    end
  end

  def late_hours_race_fixture
    actor = create(:user, :admin, is_active: true, personal_access_enabled: true)
    employee = create(:user, :employee)
    @reservation_race_user_ids = [ actor.id, employee.id ]
    dates = payroll_calendar_at(database_clock)
    category = create(:time_category)
    @reservation_race_category_id = category.id
    entry = create(:time_entry, user: employee, time_category: category, work_date: dates[:start_date] + 2.days,
      status: "completed", entry_method: "manual", approval_status: "pending", overtime_status: "none",
      start_time: payroll_time(dates[:start_date] + 2.days, hour: 8), end_time: payroll_time(dates[:start_date] + 2.days, hour: 12))
    period = create(:payroll_calendar_period, **payroll_calendar_at(capture_payroll_cutoff))
    wait_for_database_cutoff(period.cutoff_at)
    expect(Payroll::ScheduledCutoffFinalizer.new(period_id: period.id).call[:status]).to eq("finalized")
    TimeClockService.approve_entry(entry: entry.reload, approved_by: actor, note: "Synthetic late hours race")
    held = PayrollSettlementCase.find_by!(source_time_entry_id: entry.id)
    grant = PayrollIntegrationGrant.issue!(user: actor, capabilities: [ "settlement_case_management" ])
    caller = { "X-Payroll-Shared-Secret" => "late-hours-race", "X-Aire-Delegation-Token" => grant.issued_token }
    payload = { command_id: SecureRandom.uuid, expected_version: period.reload.lock_version, reason: "Reviewed synthetic race",
      target_external_pay_period_id: "901", pay_date: database_clock.to_date.iso8601, cases: [ { id: held.public_id, version: held.lock_version } ] }
    [ period, payload, caller, held ]
  end

  def race_request(path, payload, caller)
    session = ActionDispatch::Integration::Session.new(Rails.application)
    session.post(path, params: payload, headers: caller, as: :json)
    [ session.response.status, session.response.parsed_body ]
  end

  def ordered_late_hours_requests(first_work, second_work)
    entered = Queue.new
    release = Queue.new
    first_pids = Queue.new
    second_pids = Queue.new
    first = database_worker(first_pids) do
      ActiveRecord::Base.transaction do
        ActiveRecord::Base.connection.execute("SELECT pg_advisory_xact_lock(#{Payroll::BatchFinalizer::ADVISORY_LOCK_KEY})")
        entered << true
        queue_pop(release)
        first_work.call
      end
    end
    first_pid = queue_pop(first_pids)
    queue_pop(entered)
    second = database_worker(second_pids, &second_work)
    wait_for_blocker(queue_pop(second_pids), first_pid)
    release << true
    [ first.value, second.value ]
  ensure
    release << true if release
    first&.join
    second&.join
  end

  [ :retire_first, :claim_first ].each do |order|
    it "durably resolves delayed original delivery with #{order} under the finalizer lock" do
      previous = ENV["PAYROLL_SHARED_SECRET"]
      ENV["PAYROLL_SHARED_SECRET"] = "late-hours-race"
      period, original, caller, = late_hours_race_fixture
      path = "/api/v1/payroll/cockpit/periods/#{period.external_pay_period_id}/late_hours"
      recovery = original.except(:pay_date, :cases).merge(command_id: SecureRandom.uuid)
      claim = -> { race_request(path, original, caller) }
      retire = -> { race_request("#{path}/#{original[:command_id]}/recover", recovery, caller) }
      first, second = ordered_late_hours_requests(*(order == :retire_first ? [ retire, claim ] : [ claim, retire ]))
      if order == :retire_first
        expect(first).to include(200, include("status" => "no_claim"))
        expect(second.first).to eq(409)
        expect(PayrollBatch.count).to eq(1)
      else
        expect(first.first).to eq(201)
        expect(second).to include(200, include("status" => "claimed", "payroll_batch" => first.last.fetch("payroll_batch")))
        expect(PayrollBatch.count).to eq(2)
      end
    ensure
      ENV["PAYROLL_SHARED_SECRET"] = previous
    end
  end

  [ :cancel_first, :receipt_first, :cancel_before_original_replay ].each do |order|
    it "never releases a claim with accepted receipt evidence with #{order} lock acquisition" do
      previous = ENV["PAYROLL_SHARED_SECRET"]
      ENV["PAYROLL_SHARED_SECRET"] = "late-hours-race"
      period, original, caller, held = late_hours_race_fixture
      path = "/api/v1/payroll/cockpit/periods/#{period.external_pay_period_id}/late_hours"
      expect(race_request(path, original, caller).first).to eq(201)
      batch = held.reload.included_payroll_batch
      row = batch.payroll_batch_entries.sole
      cancellation = original.except(:pay_date, :cases).merge(command_id: SecureRandom.uuid,
        expected_batch_id: batch.public_id, confirm_unapplied: true)
      receipt = { event_id: SecureRandom.uuid, status: "imported", occurred_at: Time.current.iso8601(6),
        external_system: "cornerstone_payroll", external_pay_period_id: "901", external_payroll_item_id: "1001",
        source_time_entry_id: row.source_time_entry_id.to_s, source_user_uuid: row.source_user_uuid,
        contract_version: "2.0", source_line_key: row.line_key, source_kind: row.source_kind,
        total_hours: row.total_hours.to_s, regular_hours: row.regular_hours.to_s, overtime_hours: row.overtime_hours.to_s }
      cancel = -> { race_request("#{path}/#{original[:command_id]}/cancel", cancellation, caller) }
      apply = -> { race_request("/api/v1/payroll/batches/#{batch.public_id}/processing_events", receipt, caller) }
      if order == :cancel_before_original_replay
        first, second = ordered_late_hours_requests(cancel, -> { race_request(path, original, caller) })
        expect(first.first).to eq(200)
        expect(second.first).to eq(409)
        expect(held.reload.status).to eq("open")
        expect(batch.late_hours_canceled?).to be(true)
        next
      end
      first, second = ordered_late_hours_requests(*(order == :cancel_first ? [ cancel, apply ] : [ apply, cancel ]))
      expect(first.first).to eq(order == :cancel_first ? 200 : 201)
      expect(second.first).to eq(409)
      expect(PayrollEntryProcessingEvent.where(payroll_batch: batch).count).to eq(order == :cancel_first ? 0 : 1)
      expect(held.reload.status).to eq(order == :cancel_first ? "open" : "in_payroll")
      expect(batch.late_hours_canceled?).to eq(order == :cancel_first)
    ensure
      ENV["PAYROLL_SHARED_SECRET"] = previous
    end
  end
end
