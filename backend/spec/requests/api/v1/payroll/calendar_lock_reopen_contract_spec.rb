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
end
