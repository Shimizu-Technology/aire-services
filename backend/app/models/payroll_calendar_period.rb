# frozen_string_literal: true

class PayrollCalendarPeriod < ApplicationRecord
  BUSINESS_TIME_ZONE = "Pacific/Guam"
  CUTOFF_DAYS_BEFORE = 7
  CUTOFF_RULES = %w[before_pay_date after_previous_regular_payday].freeze
  SCHEMA_VERSIONS = %w[1.0 2.0].freeze
  LOCK_MODES = %w[manual scheduled].freeze
  STATUSES = %w[scheduled failed finalized].freeze
  CUTOFF_SOURCES = %w[policy override].freeze
  OVERRIDE_ACTIONS = %w[lock_now change reopen].freeze
  # A lock-now publication carries the instant the admin chose. Delivery from
  # Cornerstone can lag that instant, so it stays acceptable for this long.
  LOCK_NOW_GRACE = 30.minutes
  UNLOADED_LOCK_ROLLOUT = Object.new.freeze
  private_constant :UNLOADED_LOCK_ROLLOUT

  scope :overlapping, ->(start_date, end_date) { where("start_date <= ? AND end_date >= ?", end_date, start_date) }

  belongs_to :payroll_batch, optional: true
  has_many :payroll_calendar_period_revisions, dependent: :restrict_with_error
  has_many :payroll_outbox_events, dependent: :restrict_with_error
  has_many :targeted_payroll_settlement_cases,
           class_name: "PayrollSettlementCase",
           foreign_key: :target_payroll_calendar_period_id,
           dependent: :restrict_with_error,
           inverse_of: :target_payroll_calendar_period
  has_one :payroll_settlement_reconciliation, dependent: :restrict_with_error
  has_many :payroll_batch_supersessions, dependent: :restrict_with_error

  validates :external_pay_period_id, :start_date, :end_date, :pay_date, :cutoff_at,
            :publication_id, :request_checksum, presence: true
  validates :external_pay_period_id, uniqueness: true
  validates :publication_id,
            format: { with: /\A[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\z/i }
  validates :request_checksum, format: { with: /\A[0-9a-f]{64}\z/ }
  validates :time_zone, inclusion: { in: [ BUSINESS_TIME_ZONE ] }
  validates :cutoff_days_before, numericality: { equal_to: CUTOFF_DAYS_BEFORE }
  validates :schema_version, inclusion: { in: SCHEMA_VERSIONS }
  validates :cutoff_rule, inclusion: { in: CUTOFF_RULES }
  validates :cutoff_days, numericality: { only_integer: true, greater_than_or_equal_to: 0, less_than_or_equal_to: 31 }
  validates :schedule_version, numericality: { only_integer: true, greater_than: 0 }
  validates :lock_mode, inclusion: { in: LOCK_MODES }
  validates :status, inclusion: { in: STATUSES }
  validates :finalization_attempts, numericality: { only_integer: true, greater_than_or_equal_to: 0 }
  validates :cutoff_source, inclusion: { in: CUTOFF_SOURCES }
  validate :semimonthly_period
  validate :pay_date_after_period
  validate :cutoff_matches_policy
  validate :override_is_complete
  validate :finalized_state_is_complete
  validate :valid_overtime_policy

  attr_accessor :allow_weekly_overtime_policy_upgrade

  before_validation :capture_overtime_policy, on: :create

  scope :scheduled_locks, lambda { |config = PayrollLockRollout.find_by(id: 1)|
    scheduled = where(lock_mode: "scheduled")
    config ? scheduled.where("start_date >= ?", config.cutoff_enforcement_starts_on) : scheduled
  }

  def self.next_scheduled_cutoff_at(rollout: UNLOADED_LOCK_ROLLOUT)
    rollout = PayrollLockRollout.find_by(id: 1) if rollout.equal?(UNLOADED_LOCK_ROLLOUT)
    scheduled_locks(rollout).where.not(status: "finalized").minimum(:cutoff_at)&.in_time_zone(BUSINESS_TIME_ZONE)&.iso8601
  end

  def scheduled_lock_enforced?(rollout: UNLOADED_LOCK_ROLLOUT)
    return false if manual_lock?

    rollout = PayrollLockRollout.find_by(id: 1) if rollout.equal?(UNLOADED_LOCK_ROLLOUT)
    rollout.nil? || start_date >= rollout.cutoff_enforcement_starts_on
  end

  def manual_lock?
    lock_mode == "manual"
  end

  def cutoff_overridden?
    cutoff_source == "override"
  end

  # The policy cutoff Cornerstone would have used without an admin override.
  def default_cutoff_at
    cutoff_overridden? ? policy_cutoff_at : cutoff_at
  end

  # Earliest admin lock time: the start of the day after the period ends (Guam).
  def self.earliest_override_at(end_date)
    ActiveSupport::TimeZone[BUSINESS_TIME_ZONE].local(end_date.year, end_date.month, end_date.day).advance(days: 1)
  end

  # Latest admin lock time: 11:59 PM two days before payday (Guam).
  def self.latest_override_at(pay_date)
    day = pay_date - 2
    ActiveSupport::TimeZone[BUSINESS_TIME_ZONE].local(day.year, day.month, day.day, 23, 59)
  end

  # The nominal policy cutoff is retained; manual frozen evidence has its own instant.
  def snapshot_cutoff_at
    payroll_batch&.cutoff_at || cutoff_at
  end

  scope :due_at, lambda { |time|
    scheduled = scheduled_locks.where(status: "scheduled", cutoff_at: ..time)
    retryable_failure = scheduled_locks.where(status: "failed", cutoff_at: ..time, next_finalization_attempt_at: ..time)
    scheduled.or(retryable_failure)
  }

  def cutoff_state(now: Time.current, rollout: UNLOADED_LOCK_ROLLOUT)
    return "finalized" if status == "finalized"
    return "attention_required" if status == "failed"
    return "manual" if manual_lock?
    return "attention_required" unless scheduled_lock_enforced?(rollout: rollout)
    return "due" if cutoff_at <= now

    "upcoming"
  end

  # The earlier reopened period this one waits for (BatchFinalizer locks
  # periods in order), or nil. Matches ReopenedPeriodPendingError.
  def waiting_on_reopen
    return if status == "finalized"

    reopened = self.class.where(status: %w[scheduled failed]).where("end_date < ?", start_date)
      .where(id: PayrollBatchSupersession.select(:payroll_calendar_period_id)).order(:start_date).first
    return unless reopened

    {
      external_pay_period_id: reopened.external_pay_period_id,
      start_date: reopened.start_date.iso8601,
      end_date: reopened.end_date.iso8601,
      message: "Waiting for the reopened period #{reopened.start_date.iso8601} to #{reopened.end_date.iso8601} to lock again"
    }
  end

  def as_contract_json(now: Time.current, rollout: UNLOADED_LOCK_ROLLOUT, next_scheduled_cutoff_at: self.class.next_scheduled_cutoff_at(rollout: rollout))
    fields = {
      external_pay_period_id: external_pay_period_id,
      start_date: start_date.iso8601,
      end_date: end_date.iso8601,
      pay_date: pay_date.iso8601,
      cutoff_at: cutoff_at.in_time_zone(time_zone).iso8601,
      time_zone: time_zone,
      version: lock_version,
      schedule_version: schedule_version,
      publication_id: publication_id,
      status: status,
      cutoff_state: cutoff_state(now: now, rollout: rollout),
      payroll_batch_id: payroll_batch&.public_id,
      finalized_at: finalized_at&.in_time_zone(time_zone)&.iso8601,
      finalization_attempts: finalization_attempts,
      last_finalization_attempt_at: last_finalization_attempt_at&.in_time_zone(time_zone)&.iso8601,
      next_finalization_attempt_at: next_finalization_attempt_at&.in_time_zone(time_zone)&.iso8601,
      last_finalization_error: last_finalization_error
    }.compact
    fields[:locked_at] = payroll_batch.cutoff_at.iso8601(6) if manual_lock? && status == "finalized"
    fields[:lock_mode] = lock_mode
    fields[:cutoff_enforcement_starts_on] = cutoff_enforcement_starts_on&.iso8601
    fields[:next_scheduled_cutoff_at] = next_scheduled_cutoff_at
    fields[:cutoff_source] = cutoff_source
    if cutoff_overridden?
      fields[:policy_cutoff_at] = policy_cutoff_at.in_time_zone(time_zone).iso8601
      fields[:cutoff_override] = cutoff_override
    end
    fields[:overtime_policy] = overtime_policy if overtime_policy.present?
    # Batches a lock reopen replaced, oldest first. Kept as evidence only.
    reopens = payroll_batch_supersessions.includes(:payroll_batch).order(:id).to_a
    fields[:lock_reopens] = reopens.map(&:as_contract_json) if reopens.any?
    waiting = waiting_on_reopen
    fields[:waiting_on_reopen] = waiting if waiting
    if schema_version == "1.0"
      fields[:cutoff_days_before] = cutoff_days_before
    else
      fields[:cutoff_rule] = cutoff_rule
      fields[:cutoff_days] = cutoff_days
      fields[:previous_regular_pay_date] = previous_regular_pay_date&.iso8601 if previous_regular_pay_date
    end
    fields[:schema_version] = schema_version
    fields
  end

  private

  def capture_overtime_policy
    return if overtime_policy.present?

    self.overtime_policy = Payroll::WeeklyOvertimeAllocator.configured_policy.stringify_keys
  end

  def valid_overtime_policy
    if persisted? && will_save_change_to_overtime_policy?
      allowed_upgrade = allow_weekly_overtime_policy_upgrade && status != "finalized" && finalized_at.nil? && payroll_batch_id.nil? &&
        cutoff_at > Time.current && !Payroll::WeeklyOvertimeAllocator.supported_policy?(overtime_policy_in_database) &&
        Payroll::WeeklyOvertimeAllocator.supported_policy?(overtime_policy)
      errors.add(:overtime_policy, "cannot change after the calendar is published") unless allowed_upgrade
    end
    return if overtime_policy.blank? # Existing calendars require an explicit operator policy decision.

    return if persisted? && !will_save_change_to_overtime_policy? # Preserve immutable legacy history.

    unless Payroll::WeeklyOvertimeAllocator.supported_policy?(overtime_policy)
      errors.add(:overtime_policy, "must use the weekly-only 40-hour Sunday–Saturday Guam policy")
    end
  end

  def semimonthly_period
    return if start_date.blank? || end_date.blank?

    first_half = start_date.day == 1 && end_date == Date.new(start_date.year, start_date.month, 15)
    second_half = start_date.day == 16 && end_date == start_date.end_of_month
    errors.add(:base, "period must be the 1st–15th or 16th–month end") unless first_half || second_half
  end

  def pay_date_after_period
    return if pay_date.blank? || end_date.blank? || pay_date > end_date

    errors.add(:pay_date, "must be after the period end")
  end

  def cutoff_matches_policy
    return if cutoff_at.blank? || pay_date.blank? || time_zone.blank?
    return unless time_zone == BUSINESS_TIME_ZONE
    policy_instant = cutoff_overridden? ? policy_cutoff_at : cutoff_at
    return if policy_instant.blank?

    local_cutoff_date = policy_instant.in_time_zone(time_zone).to_date
    if schema_version == "1.0"
      if cutoff_rule != "before_pay_date" || cutoff_days != 7 || previous_regular_pay_date.present?
        errors.add(:base, "version 1.0 requires the original seven-day cutoff policy")
      end
      errors.add(:cutoff_at, "must fall seven calendar days before the pay date in Pacific/Guam") unless local_cutoff_date == pay_date - 7
    elsif schema_version == "2.0"
      basis = cutoff_rule == "after_previous_regular_payday" ? previous_regular_pay_date : pay_date
      if cutoff_rule == "after_previous_regular_payday" && (basis.nil? || basis >= pay_date)
        errors.add(:previous_regular_pay_date, "must precede the target pay date")
      elsif cutoff_rule == "before_pay_date" && previous_regular_pay_date.present?
        errors.add(:previous_regular_pay_date, "must be blank for a pay-date cutoff")
      elsif basis && cutoff_days && local_cutoff_date != (cutoff_rule == "after_previous_regular_payday" ? basis + cutoff_days : basis - cutoff_days)
        errors.add(cutoff_overridden? ? :policy_cutoff_at : :cutoff_at, "does not match the published cutoff policy")
      end
      if cutoff_rule == "after_previous_regular_payday" && local_cutoff_date >= pay_date
        errors.add(:cutoff_at, "must precede the target pay date")
      end
    end
  end

  def override_is_complete
    if cutoff_source == "policy"
      errors.add(:base, "a policy cutoff cannot carry override details") if policy_cutoff_at.present? || cutoff_override.present?
      return
    end
    return unless cutoff_overridden?

    errors.add(:policy_cutoff_at, "is required for an overridden cutoff") if policy_cutoff_at.blank?
    errors.add(:lock_mode, "must be scheduled to override its cutoff") unless lock_mode == "scheduled"
    details = cutoff_override.is_a?(Hash) ? cutoff_override : {}
    errors.add(:cutoff_override, "must include a reason") if details["reason"].to_s.strip.blank?
    errors.add(:cutoff_override, "must use a supported action") unless OVERRIDE_ACTIONS.include?(details["action"])
    return if cutoff_at.blank? || end_date.blank? || pay_date.blank?

    errors.add(:cutoff_at, "must be after the period's last day") unless cutoff_at >= self.class.earliest_override_at(end_date)
    errors.add(:cutoff_at, "must be at least two days before the pay date") unless cutoff_at <= self.class.latest_override_at(pay_date)
  end

  def finalized_state_is_complete
    return unless status == "finalized"
    return if payroll_batch_id.present? && finalized_at.present?

    errors.add(:base, "finalized periods require a payroll batch and finalized timestamp")
  end
end
