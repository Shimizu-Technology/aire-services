# frozen_string_literal: true

require "rails_helper"
require_relative "../../../../support/payroll_cutoff_override_helpers"

# Replays the reopen publication Cornerstone pins in its
# spec/services/aire_payroll_calendar/lock_reopen_spec.rb. Keep the two
# copies of spec/fixtures/files/aire_lock_reopen_publication.json identical.
RSpec.describe "Payroll lock reopen publication contract", type: :request do
  include ActiveSupport::Testing::TimeHelpers
  include PayrollCutoffOverrideHelpers

  let(:secret) { "calendar-shared-secret" }
  let(:headers) { { "X-Shared-Secret" => secret, "Content-Type" => "application/json" } }

  around do |example|
    previous = ENV["PAYROLL_SHARED_SECRET"]
    ENV["PAYROLL_SHARED_SECRET"] = secret
    example.run
  ensure
    ENV["PAYROLL_SHARED_SECRET"] = previous
  end

  let(:fixture) { JSON.parse(file_fixture("aire_lock_reopen_publication.json").read) }

  it "accepts the pinned payload shape and keeps the reopen details verbatim" do
    PayrollLockRollout.configure!(starts_on: "2026-10-16", actor: "test operator", reason: "Approved test rollout")
    attributes = travel_to(ActiveSupport::TimeZone["Pacific/Guam"].local(2026, 12, 23, 9)) do
      Payroll::CalendarPeriodPublisher.new(fixture.merge("external_pay_period_id" => SecureRandom.uuid)).attributes
    end

    expect(attributes.fetch(:cutoff_source)).to eq("override")
    expect(attributes.fetch(:cutoff_override)).to eq(fixture.fetch("cutoff_override"))
    expect(attributes.fetch(:cutoff_at)).to eq(Time.iso8601(fixture.fetch("cutoff_at")))
  end

  # The database guard compares cutoffs with its own clock, so the replay
  # moves the fixture's dates to a period that has just ended.
  def receipt(event_id)
    { event_id: event_id, status: "imported", occurred_at: Time.current.iso8601,
      external_system: "cornerstone_payroll", external_pay_period_id: "187" }.to_json
  end

  it "reopens a locked period over HTTP, then never offers the old batch as finalized" do
    dates = ended_period_dates
    configure_lock_rollout!(dates)
    base = policy_publication(dates)
    Payroll::CalendarPeriodPublisher.new(base).call
    locked_at = (PayrollClockHelpers.database_clock + 1.second).change(usec: 0)
    PayrollClockHelpers.wait_for_database_cutoff(locked_at)
    Payroll::CalendarPeriodPublisher.new(override_publication(base, cutoff_at: locked_at, action: "lock_now")).call
    travel_to(locked_at + 1.minute) { Payroll::ScheduledCutoffFinalizer.call_due }
    period = PayrollCalendarPeriod.find_by!(external_pay_period_id: base.fetch(:external_pay_period_id))
    batch = period.payroll_batch
    # Cornerstone fetched the batch before the reopen...
    get "/api/v1/payroll/batches/#{batch.public_id}", headers: headers
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig("export", "readiness_status")).to eq("finalized")

    reopen = fixture.merge(
      base.slice(:external_pay_period_id, :start_date, :end_date, :pay_date, :cutoff_rule, :cutoff_days, :cutoff_enforcement_starts_on).stringify_keys
    ).except("previous_regular_pay_date").merge(
      "schedule_version" => 3,
      "publication_id" => SecureRandom.uuid,
      "cutoff_at" => base.fetch(:cutoff_at),
      "policy_cutoff_at" => base.fetch(:cutoff_at),
      "cutoff_override" => fixture.fetch("cutoff_override").merge(
        "supersedes_payroll_batch_id" => batch.public_id, "previous_cutoff_at" => locked_at.iso8601
      )
    )
    put "/api/v1/payroll/calendar_periods/#{reopen.fetch("external_pay_period_id")}", params: reopen.to_json, headers: headers
    expect(response).to have_http_status(:ok).or have_http_status(:created)
    expect(response.parsed_body.dig("payroll_calendar_period", "cutoff_override"))
      .to include("action" => "reopen", "supersedes_payroll_batch_id" => batch.public_id)

    expect(period.reload).to have_attributes(status: "scheduled", payroll_batch_id: nil, schedule_version: 3)
    json = period.as_contract_json
    expect(json[:cutoff_override]).to include("action" => "reopen", "supersedes_payroll_batch_id" => batch.public_id)
    expect(json[:lock_reopens].sole).to include(payroll_batch_id: batch.public_id, reason: fixture.dig("cutoff_override", "reason"))

    # ...but a fetch now says it was replaced, and its receipt is refused.
    get "/api/v1/payroll/batches/#{batch.public_id}", headers: headers
    expect(response).to have_http_status(:gone)
    expect(response.parsed_body).to include("status" => "superseded", "readiness_status" => "superseded")
    expect do
      post "/api/v1/payroll/batches/#{batch.public_id}/processing_events", params: receipt("after-reopen"), headers: headers
    end.not_to change(PayrollBatchProcessingEvent, :count)
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body).to include("status" => "superseded")
    get "/api/v1/payroll/batches", headers: headers
    expect(response.parsed_body.fetch("payroll_batches").map { |row| row["id"] }).not_to include(batch.public_id)
  end

  it "answers 409, not 500, when a reopen commits between the receipt check and its insert" do
    dates = ended_period_dates
    configure_lock_rollout!(dates)
    base = policy_publication(dates)
    Payroll::CalendarPeriodPublisher.new(base).call
    locked_at = (PayrollClockHelpers.database_clock + 1.second).change(usec: 0)
    PayrollClockHelpers.wait_for_database_cutoff(locked_at)
    Payroll::CalendarPeriodPublisher.new(override_publication(base, cutoff_at: locked_at, action: "lock_now")).call
    travel_to(locked_at + 1.minute) { Payroll::ScheduledCutoffFinalizer.call_due }
    batch = PayrollCalendarPeriod.find_by!(external_pay_period_id: base.fetch(:external_pay_period_id)).payroll_batch
    publication = override_publication(base, cutoff_at: Time.iso8601(base.fetch(:cutoff_at)), action: "reopen", version: 3)
    publication[:cutoff_override][:supersedes_payroll_batch_id] = batch.public_id
    publication[:cutoff_override][:previous_cutoff_at] = locked_at.iso8601
    Payroll::CalendarPeriodPublisher.new(publication).call
    # The controller's early check still sees the batch as live.
    allow_any_instance_of(PayrollBatch).to receive(:superseded?).and_return(false)

    post "/api/v1/payroll/batches/#{batch.public_id}/processing_events", params: receipt("racing-receipt"), headers: headers
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body).to include("status" => "superseded")
    expect(PayrollBatchProcessingEvent.where(payroll_batch: batch)).to be_empty
  end

  describe "reopen guards over HTTP" do
    let(:dates) { ended_period_dates }
    let(:base) { policy_publication(dates) }
    let(:period) { PayrollCalendarPeriod.find_by!(external_pay_period_id: base.fetch(:external_pay_period_id)) }

    def lock!
      configure_lock_rollout!(dates)
      Payroll::CalendarPeriodPublisher.new(base).call
      @locked_at = (PayrollClockHelpers.database_clock + 1.second).change(usec: 0)
      PayrollClockHelpers.wait_for_database_cutoff(@locked_at)
      Payroll::CalendarPeriodPublisher.new(override_publication(base, cutoff_at: @locked_at, action: "lock_now")).call
      travel_to(@locked_at + 1.minute) { Payroll::ScheduledCutoffFinalizer.call_due }
      period.reload.payroll_batch
    end

    def reopen_body(batch, **changes)
      publication = override_publication(base, cutoff_at: Time.iso8601(base.fetch(:cutoff_at)), action: "reopen", version: 3)
      publication[:cutoff_override][:supersedes_payroll_batch_id] = batch.public_id
      publication[:cutoff_override][:previous_cutoff_at] = @locked_at.iso8601
      publication.merge(changes)
    end

    it "refuses a reopen that also changes the payday with a 409, and keeps the batch" do
      batch = lock!
      body = reopen_body(batch, pay_date: (dates.fetch(:pay_date) + 1).iso8601)
      put "/api/v1/payroll/calendar_periods/#{base.fetch(:external_pay_period_id)}", params: body.to_json, headers: headers

      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body.fetch("error")).to match(/only move the lock time.*pay date/)
      expect(period.reload).to have_attributes(status: "finalized", payroll_batch_id: batch.id)
      expect(batch.reload).not_to be_superseded
    end

    it "accepts a reopen that keeps every protected field" do
      batch = lock!
      put "/api/v1/payroll/calendar_periods/#{base.fetch(:external_pay_period_id)}", params: reopen_body(batch).to_json, headers: headers

      expect(response).to have_http_status(:ok).or have_http_status(:created)
      expect(batch.reload).to be_superseded
    end

    it "makes a manual admin finalization of a later range wait for the reopened period" do
      batch = lock!
      put "/api/v1/payroll/calendar_periods/#{base.fetch(:external_pay_period_id)}", params: reopen_body(batch).to_json, headers: headers
      expect(batch.reload).to be_superseded
      admin = create(:user, :admin)
      later_start = dates.fetch(:end_date) + 1
      later_end = later_start.day == 1 ? later_start.change(day: 15) : later_start.end_of_month

      expect do
        post "/api/v1/admin/payroll_batches", params: { start_date: later_start.iso8601, end_date: later_end.iso8601 },
          headers: { "Authorization" => "Bearer test_token_#{admin.id}" }
      end.not_to change(PayrollBatch, :count)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("error")).to match(/Waiting for the reopened period/)
    end

    it "lets an operator finish locking a failed reopened period, while later periods show they are waiting" do
      next_start = dates.fetch(:end_date) + 1
      next_end = next_start.day == 1 ? next_start.change(day: 15) : next_start.end_of_month
      batch = lock!
      later = policy_publication({ start_date: next_start, end_date: next_end, pay_date: next_end + 10 },
        external_id: "6c6f636b-0000-4000-8000-0000000000f4")
      Payroll::CalendarPeriodPublisher.new(later).call
      put "/api/v1/payroll/calendar_periods/#{base.fetch(:external_pay_period_id)}", params: reopen_body(batch).to_json, headers: headers
      expect(batch.reload).to be_superseded
      # The new lock failed and its retries ran out.
      PayrollCalendarPeriod.where(id: period.id).update_all(status: "failed", next_finalization_attempt_at: nil, last_finalization_error: "Source ledger was busy")

      later_period = PayrollCalendarPeriod.find_by!(external_pay_period_id: later.fetch(:external_pay_period_id))
      expect(later_period.as_contract_json[:waiting_on_reopen]).to include(
        external_pay_period_id: period.external_pay_period_id, message: /Waiting for the reopened period/
      )
      expect(Payroll::PeriodHandoffState.new(later_period).as_json[:waiting_on_reopen]).to include(start_date: dates.fetch(:start_date).iso8601)

      travel_to(Time.iso8601(base.fetch(:cutoff_at)) + 1.minute) do
        expect(Payroll::ScheduledCutoffFinalizer.call_due).to be_empty
        expect(period.reload).to have_attributes(status: "failed", payroll_batch_id: nil)

        admin = create(:user, :admin, is_active: true, personal_access_enabled: true)
        grant = PayrollIntegrationGrant.issue!(user: admin, capabilities: %w[payroll_finalization])
        cockpit = { "X-Payroll-Shared-Secret" => secret, "X-Aire-Delegation-Token" => grant.issued_token,
                    "Content-Type" => "application/json" }
        post "/api/v1/payroll/cockpit/periods/#{period.external_pay_period_id}/finalize",
          params: { command_id: SecureRandom.uuid, expected_version: period.lock_version, reason: "Finish the reopened lock" }.to_json,
          headers: cockpit
        expect(response).to have_http_status(:accepted)
        expect(response.parsed_body.dig("result", "status")).to eq("finalized")
        expect(period.reload).to have_attributes(status: "finalized")
        expect(period.payroll_batch).to have_attributes(reopen_generation: 1)
        expect(later_period.reload.as_contract_json).not_to have_key(:waiting_on_reopen)
      end
    end
  end
end
