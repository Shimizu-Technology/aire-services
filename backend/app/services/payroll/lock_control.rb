# frozen_string_literal: true

module Payroll
  # The next scheduled AIRE lock and the admin actions for it. Cornerstone
  # Payroll stays the source of truth: AIRE asks it to change the lock time,
  # and the change takes effect here when Cornerstone republishes the period.
  class LockControl
    ACTIONS = %w[lock_now change reset].freeze
    REASON_MAX = 500
    # Matches Cornerstone: a new time must be this far ahead, and the lock in
    # effect can't change once it is this close, so delivery lands in time.
    MIN_LEAD = 15.minutes
    REQUESTED = "payroll_calendar_period.cutoff_change_requested"
    # Written under the shared fence lock before the outbound call, so a request
    # in flight is durable and visible to fence activation until REQUESTED records its outcome.
    ATTEMPTED = "payroll_calendar_period.cutoff_change_attempted"
    PROCESSING = "A lock-time change may still be processing. Check this page in a minute before trying again."
    REJECTED = "payroll_calendar_period.publication_rejected"

    class Error < StandardError; end

    # A schedule version from untrusted metadata, or nil unless it is one the publisher could accept
    # (CalendarPeriodPublisher: a positive PostgreSQL integer), parsed in Ruby so it never reaches a SQL
    # integer cast. Shared by every lookup that treats a version as resolution evidence (here and
    # PeriodOwnershipFence::Inventory), so an out-of-range one never counts, including in old rows.
    def self.safe_version(value)
      version = Integer(value.to_s, 10)
      version if version.between?(1, CalendarPeriodPublisher::MAX_SCHEDULE_VERSION)
    rescue ArgumentError, TypeError
      nil
    end

    def self.period
      PayrollCalendarPeriod.scheduled_locks.where(status: %w[scheduled failed]).order(:cutoff_at, :id).first
    end

    def self.state(now: Time.current, period: self.period)
      return unless ConnectedPayrollMode.enabled? && period

      new(period: period, now: now).state
    end

    def initialize(period:, now: Time.current)
      @period = period
      @now = now
    end

    def state
      earliest = PayrollCalendarPeriod.earliest_override_at(period.end_date)
      latest = PayrollCalendarPeriod.latest_override_at(period.pay_date)
      {
        period: {
          id: period.id,
          external_pay_period_id: period.external_pay_period_id,
          start_date: period.start_date.iso8601,
          end_date: period.end_date.iso8601,
          pay_date: period.pay_date.iso8601
        },
        publication_id: period.publication_id,
        schedule_version: period.schedule_version,
        status: period.status,
        cutoff_state: period.cutoff_state(now: now),
        cutoff_at: local(period.cutoff_at),
        cutoff_source: period.cutoff_source,
        default_cutoff_at: local(period.default_cutoff_at),
        override: override_json,
        earliest_cutoff_at: local([ earliest, self.class.earliest_change_at(now) ].max),
        latest_cutoff_at: local(latest),
        lock_now_available_at: local(earliest),
        can_change: changeable?,
        can_lock_now: changeable? && now >= earliest && now <= latest,
        can_reset: changeable? && period.cutoff_overridden? && period.default_cutoff_at >= now + MIN_LEAD,
        pending_change: pending_change,
        unavailable_reason: unavailable_reason
      }
    end

    # The first whole minute at least MIN_LEAD from now.
    def self.earliest_change_at(now)
      lead = now + MIN_LEAD
      rounded = lead.change(sec: 0, usec: 0)
      rounded < lead ? rounded + 1.minute : rounded
    end

    # Cornerstone refused or AIRE could not apply this publication. Kept so
    # the lock card can explain why an accepted change never arrived.
    def self.record_rejection!(external_pay_period_id:, schedule_version:, publication_id:, error:, cutoff_at: nil, cutoff_source: nil)
      period = PayrollCalendarPeriod.find_by(external_pay_period_id: external_pay_period_id.to_s)
      version = Integer(schedule_version.to_s, 10, exception: false)
      return unless period && version && version > period.schedule_version

      AuditLog.record!(
        action: REJECTED, actor: nil, actor_kind: "integration", source: "integration", event_category: "payroll",
        outcome: "failed", auditable: period,
        metadata: { external_pay_period_id: period.external_pay_period_id, schedule_version: version,
                    publication_id: publication_id.to_s.presence, error: error.to_s.truncate(500),
                    # What the refused publication asked for, so fence activation can tell whether it answers a given request.
                    cutoff_at: cutoff_at.to_s.presence, cutoff_source: cutoff_source.to_s.presence }.compact
      )
    rescue StandardError => e
      Rails.logger.error("Payroll calendar rejection could not be recorded: #{e.class}: #{e.message}")
    end

    # Validates locally for a clear message, then asks Cornerstone. AIRE is
    # updated later by Cornerstone's publication, never by this call.
    def request!(user:, action:, reason:, publication_id:, request_id:, cutoff_at: nil)
      raise Error, "Owner or admin access required" unless user&.can_manage_payroll?
      ActiveRecord::Base.transaction { PeriodOwnershipFence.require_period_writable!(period: period) }
      raise Error, "Choose lock now, change, or reset" unless ACTIONS.include?(action.to_s)
      raise Error, "This pay period changed. Refresh and try again." unless publication_id.to_s == period.publication_id

      reason = reason.to_s.strip
      raise Error, "Enter a reason for the change" if reason.blank?
      raise Error, "Keep the reason under #{REASON_MAX} characters" if reason.length > REASON_MAX

      target = validate_action!(action.to_s, cutoff_at)
      attempt_id = nil
      with_change_lock do
        # A timed-out request may still have gone through; give Cornerstone a minute to publish it.
        recent = AuditLog.where(action: REQUESTED, auditable: period)
          .where("occurred_at > ?", Time.current - 1.minute).order(occurred_at: :desc, id: :desc).first
        raise Error, PROCESSING if recent&.outcome == "deferred"

        attempt_id = record_attempt!(user, action, target, reason)
        begin
          change = CutoffChangeClient.new.request_change(
            external_pay_period_id: period.external_pay_period_id,
            action: action.to_s,
            cutoff_at: target,
            reason: reason,
            actor: actor_json(user),
            request_id: request_id
          )
        rescue CutoffChangeClient::Unconfirmed => e
          # Recorded before the lock is released, so the next request sees it.
          audit!(user, action, target, reason, "deferred", attempt_id: attempt_id, error: e.message)
          raise
        end
        audit!(user, action, target, reason, "succeeded", attempt_id: attempt_id, change: change)
        change
      end
    rescue CutoffChangeClient::Unconfirmed
      raise
    rescue CutoffChangeClient::Error => e
      # Cornerstone's own refusal, or a failure before anything was sent, proves nothing was applied.
      # Any other failure (a dropped connection, a 5xx, an unexpected response) may have happened
      # after Cornerstone committed.
      audit!(user, action, target, reason, "failed", attempt_id: attempt_id, error: e.message,
             uncertain: !(e.is_a?(CutoffChangeClient::Rejected) || e.is_a?(CutoffChangeClient::NotSent)))
      raise
    end

    private

    attr_reader :period, :now

    def changeable?
      unavailable_reason.nil?
    end

    def unavailable_reason
      return "Connected payroll is paused" unless ConnectedPayrollMode.enabled?
      return "Native Cornerstone Payroll timekeeping owns this pay period" if PeriodOwnershipFence.period_fenced?(period: period, lock: nil)
      return "This period locks manually from Cornerstone Payroll" unless period.scheduled_lock_enforced?
      return "This period needs attention before its lock time can change" unless period.status == "scheduled"
      return "This period is already locking" if period.cutoff_at <= now
      return "AIRE locks these hours in under 15 minutes, so the lock time can no longer change" if period.cutoff_at < now + MIN_LEAD
      return "It is too close to payday to change the lock time" if PayrollCalendarPeriod.latest_override_at(period.pay_date) <= now

      nil
    end

    def validate_action!(action, cutoff_at)
      raise Error, unavailable_reason || "This lock time cannot change now" unless changeable?

      case action
      when "lock_now"
        earliest = PayrollCalendarPeriod.earliest_override_at(period.end_date)
        raise Error, "Lock now is available after the period ends (#{earliest.strftime('%b %-d')})" if now < earliest

        nil
      when "change"
        time = parse_time(cutoff_at)
        earliest = PayrollCalendarPeriod.earliest_override_at(period.end_date)
        latest = PayrollCalendarPeriod.latest_override_at(period.pay_date)
        raise Error, "Choose a time at least 15 minutes from now" if time < now + MIN_LEAD
        raise Error, "Choose a time after the period ends" if time < earliest
        raise Error, "Choose a time at least two days before payday" if time > latest

        time
      when "reset"
        raise Error, "This period already uses the default lock time" unless period.cutoff_overridden?
        unless period.default_cutoff_at >= now + MIN_LEAD
          raise Error, "The default lock time is less than 15 minutes away. Use Lock now instead."
        end

        nil
      end
    end

    def parse_time(value)
      text = value.to_s
      raise Error, "Choose a new lock time" if text.blank?
      raise Error, "Choose a valid lock time" unless text.match?(/(?:Z|[+-]\d{2}:\d{2})\z/i)

      Time.iso8601(text).in_time_zone(PayrollCalendarPeriod::BUSINESS_TIME_ZONE).change(sec: 0)
    rescue ArgumentError
      raise Error, "Choose a valid lock time"
    end

    def actor_json(user)
      link = PayrollAccountLink.active.find_by(user: user, external_system: PayrollAccountLink::EXTERNAL_SYSTEM)
      {
        system: "aire_services",
        user_id: user.id,
        name: user.full_name,
        email: user.email,
        role: user.role,
        payroll_user_id: link&.external_actor_id
      }.compact
    end

    # A change an AIRE admin asked for that Cornerstone accepted but AIRE has
    # not applied yet. AIRE doesn't see changes made in Cornerstone until they
    # arrive, so this covers only requests made here. Nothing once this lock
    # has passed: the change can no longer matter.
    def pending_change
      return if period.cutoff_at <= now

      request = AuditLog.where(action: REQUESTED, outcome: "succeeded", auditable: period).order(occurred_at: :desc, id: :desc).first
      version = request&.metadata&.fetch("cornerstone_schedule_version", nil).to_i
      return unless version > period.schedule_version

      rejection = AuditLog.where(action: REJECTED, auditable: period).order(occurred_at: :desc, id: :desc).detect do |row|
        rejected = self.class.safe_version(row.metadata.is_a?(Hash) ? row.metadata["schedule_version"] : nil)
        rejected && rejected >= version
      end
      {
        state: rejection ? "rejected" : (expired?(request.metadata) ? "expired" : "pending"),
        action: request.metadata["requested_action"],
        cutoff_at: request.metadata["cornerstone_cutoff_at"],
        requested_by_name: request.actor_name,
        requested_at: request.occurred_at.in_time_zone(PayrollCalendarPeriod::BUSINESS_TIME_ZONE).iso8601,
        error: rejection&.metadata&.fetch("error", nil)
      }
    end

    # Its time passed before it arrived, so AIRE would refuse it now
    # (CalendarPeriodPublisher#validate_publishable_time!).
    def expired?(metadata)
      cutoff_at = Time.iso8601(metadata["cornerstone_cutoff_at"].to_s)
      return cutoff_at < now - PayrollCalendarPeriod::LOCK_NOW_GRACE if metadata["requested_action"] == "lock_now"

      cutoff_at <= now
    rescue ArgumentError
      false
    end

    def override_json
      return unless period.cutoff_overridden?

      details = period.cutoff_override
      {
        action: details["action"],
        reason: details["reason"],
        set_at: details["set_at"],
        set_by_name: details.dig("set_by", "name"),
        set_by_system: details.dig("set_by", "system"),
        previous_cutoff_at: details["previous_cutoff_at"]
      }
    end

    # One request per period at a time, across processes, without holding a row lock during the HTTP call.
    # A session advisory lock: needs a direct (non-pooled) database connection, which production uses.
    def with_change_lock
      connection = ActiveRecord::Base.connection
      key = Zlib.crc32("payroll_cutoff_change:#{period.id}")
      raise Error, PROCESSING unless connection.select_value(ActiveRecord::Base.sanitize_sql_array([ "SELECT pg_try_advisory_lock(?)", key ]))

      begin
        yield
      ensure
        connection.select_value(ActiveRecord::Base.sanitize_sql_array([ "SELECT pg_advisory_unlock(?)", key ]))
      end
    end

    # The authoritative fence check for this request. The shared fence lock is held only
    # until this transaction commits, so the check and the durable ATTEMPTED record are one
    # atomic step: activation either runs first (this refuses) or sees the record and
    # accounts for an unresolved request, even though the HTTP call below holds no lock.
    def record_attempt!(user, action, target, reason)
      attempt_id = SecureRandom.uuid
      ActiveRecord::Base.transaction do
        PeriodOwnershipFence.require_period_writable!(period: period)
        AuditLog.record!(
          action: ATTEMPTED,
          actor: user,
          source: "admin",
          event_category: "payroll",
          outcome: "succeeded",
          auditable: period,
          metadata: {
            request_id: attempt_id,
            external_pay_period_id: period.external_pay_period_id,
            requested_action: action.to_s,
            requested_cutoff_at: target&.iso8601,
            current_cutoff_at: period.cutoff_at.iso8601,
            schedule_version: period.schedule_version,
            reason: reason
          }.compact
        )
      end
      attempt_id
    end

    # Outcomes are written under the same shared fence lock as the attempt, so fence activation
    # (exclusive lock) can never see an attempt, then have its outcome commit part-way through the
    # inventory. Not a fence check: an outcome must be recorded even if the fence went up meanwhile.
    # `request_id` is the attempt's own id; it is the only thing that lets this outcome clear that attempt.
    def audit!(user, action, target, reason, outcome, attempt_id: nil, change: nil, error: nil, uncertain: false)
      ActiveRecord::Base.transaction do
        PeriodOwnershipFence.acquire_shared_lock!
        AuditLog.record!(
          action: REQUESTED,
          actor: user,
          source: "admin",
          event_category: "payroll",
          outcome: outcome,
          auditable: period,
          metadata: {
            request_id: attempt_id,
            external_pay_period_id: period.external_pay_period_id,
            requested_action: action.to_s,
            requested_cutoff_at: target&.iso8601,
            current_cutoff_at: period.cutoff_at.iso8601,
            schedule_version: period.schedule_version,
            reason: reason,
            cornerstone_override_id: change&.fetch("override_id", nil),
            cornerstone_cutoff_at: change&.fetch("cutoff_at", nil),
            cornerstone_schedule_version: change&.dig("publication", "schedule_version"),
            delivery_uncertain: uncertain ? true : nil,
            error: error
          }.compact
        )
      end
    end

    def local(time)
      time&.in_time_zone(PayrollCalendarPeriod::BUSINESS_TIME_ZONE)&.iso8601
    end
  end
end
