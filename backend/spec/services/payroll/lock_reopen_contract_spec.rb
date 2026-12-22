# frozen_string_literal: true

require "rails_helper"
require_relative "../../support/payroll_cutoff_override_helpers"

# Replays the reopen publication Cornerstone pins in its
# spec/services/aire_payroll_calendar/lock_reopen_spec.rb. Keep the two
# copies of spec/fixtures/files/aire_lock_reopen_publication.json identical.
RSpec.describe "Payroll lock reopen publication contract" do
  include ActiveSupport::Testing::TimeHelpers
  include PayrollCutoffOverrideHelpers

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
  it "reopens a locked period when the pinned publication arrives" do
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
    Payroll::CalendarPeriodPublisher.new(reopen).call

    expect(period.reload).to have_attributes(status: "scheduled", payroll_batch_id: nil, schedule_version: 3)
    json = period.as_contract_json
    expect(json[:cutoff_override]).to include("action" => "reopen", "supersedes_payroll_batch_id" => batch.public_id)
    expect(json[:lock_reopens].sole).to include(payroll_batch_id: batch.public_id, reason: fixture.dig("cutoff_override", "reason"))
  end
end
