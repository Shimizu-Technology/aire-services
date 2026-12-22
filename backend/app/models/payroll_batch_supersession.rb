# frozen_string_literal: true

# A lock reopen from Cornerstone Payroll replaced this finalized batch before
# any of its hours were imported or paid. The batch and its rows stay as
# evidence; this append-only row says they no longer represent wages.
class PayrollBatchSupersession < ApplicationRecord
  REASON_MAX = 500

  belongs_to :payroll_batch, inverse_of: :payroll_batch_supersession
  belongs_to :payroll_calendar_period

  validates :reopen_id, :publication_id, presence: true, uniqueness: true
  validates :reason, presence: true, length: { maximum: REASON_MAX }
  validates :schedule_version, numericality: { only_integer: true, greater_than: 0 }
  validates :previous_cutoff_at, :new_cutoff_at, :superseded_at, presence: true
  validate :actor_named

  def readonly?
    persisted?
  end

  def as_contract_json
    {
      reopen_id: reopen_id,
      payroll_batch_id: payroll_batch.public_id,
      reason: reason,
      set_by: set_by,
      superseded_at: superseded_at.in_time_zone(PayrollCalendarPeriod::BUSINESS_TIME_ZONE).iso8601,
      previous_cutoff_at: previous_cutoff_at.in_time_zone(PayrollCalendarPeriod::BUSINESS_TIME_ZONE).iso8601,
      new_cutoff_at: new_cutoff_at.in_time_zone(PayrollCalendarPeriod::BUSINESS_TIME_ZONE).iso8601,
      schedule_version: schedule_version,
      publication_id: publication_id
    }
  end

  private

  def actor_named
    errors.add(:set_by, "must name who reopened the lock") unless set_by.is_a?(Hash) && set_by["name"].to_s.strip.present?
  end
end
