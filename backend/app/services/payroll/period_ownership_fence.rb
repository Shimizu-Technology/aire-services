# frozen_string_literal: true

module Payroll
  # Companion AIRE side of the two-sided dated period ownership fence (p3.16, #889).
  #
  # Ownership follows Guam work dates, never pay dates:
  #   - end_date < native_effective_on                    -> :legacy (AIRE owns it)
  #   - start_date >= native_effective_on                 -> :native (Payroll owns it)
  #   - start_date < native_effective_on <= end_date      -> :boundary_overlap (fail closed)
  #
  # Dark gate: admin handshake endpoints require PAYROLL_PERIOD_OWNERSHIP_FENCE_ENABLED=true.
  # Writer guards do NOT check the env flag: once a fence row exists and is fenced,
  # it keeps enforcing even if the flag is later turned off (fail closed).
  #
  # Locking:
  #   - Writers call require_* inside their transaction, acquiring a shared
  #     advisory lock plus the singleton fence row FOR SHARE.
  #   - Fence transitions acquire the exclusive advisory lock plus FOR UPDATE,
  #     eliminating TOCTOU races even before the first fence row exists.
  module PeriodOwnershipFence
    CONTRACT_VERSION = 1
    SOURCE_KEY = "aire_services"
    NATIVE_OWNED_CODE = "period_owned_by_native_timekeeping"
    OWNERSHIPS = %i[unconfigured legacy native boundary_overlap].freeze
    ADVISORY_LOCK_KEY = 638_318_289
    # Held (shared, per database session) by an outbox worker from its final fence check until its HTTP
    # send has finished. Activation takes it exclusively without waiting, so it can neither run while a
    # send is in progress nor let a new one start before it commits.
    SEND_LOCK_KEY = 638_318_290
    MAX_GENERATION = 2_147_483_647
    LOCK_MODES = {
      "FOR SHARE" => "FOR SHARE",
      :share => "FOR SHARE",
      "FOR UPDATE" => "FOR UPDATE",
      :update => "FOR UPDATE"
    }.freeze

    # Raised when a caller requests a fence row/advisory lock outside an open DB transaction.
    class LockOutsideTransactionError < ArgumentError; end

    # Stable failure of an admin handshake step.
    class Error < StandardError
      attr_reader :code, :status, :details

      def initialize(code, message, status: :unprocessable_entity, details: {})
        @code = code
        @status = status
        @details = details
        super(message)
      end
    end

    # Raised when an AIRE writer attempts to mutate a date or pay period owned
    # by native Cornerstone Payroll timekeeping (or spanning the boundary).
    class PeriodOwnedByNative < StandardError
      attr_reader :code, :status, :details

      def initialize(message, details: {})
        @code = NATIVE_OWNED_CODE
        @status = :conflict
        @details = details
        super(message)
      end
    end

    module_function

    # Only the documented value opts in. Rails' boolean cast treats any unrecognized
    # string (for example "disabled") as true, which would open the dark gate.
    def enabled?(env: ENV)
      env["PAYROLL_PERIOD_OWNERSHIP_FENCE_ENABLED"].to_s.strip.downcase == "true"
    end

    # One bound for every precreated_drafts input (activation body and inventory query).
    def validate_draft_count!(value, name = "precreated_drafts")
      return 0 if value.nil? || value == ""
      return value if value.is_a?(Integer) && value.between?(0, MAX_GENERATION)

      raise Error.new("invalid_fence_request", "#{name} must be an integer between 0 and #{MAX_GENERATION}.")
    end

    def require_open_transaction!(lock_description)
      return if ActiveRecord::Base.connection.transaction_open?

      raise LockOutsideTransactionError,
            "PeriodOwnershipFence #{lock_description} requires an open database transaction (pass lock: nil for read-only checks)."
    end

    def normalize_lock!(lock)
      return nil if lock.nil? || lock == false

      LOCK_MODES.fetch(lock) do
        raise ArgumentError, "Unsupported PeriodOwnershipFence lock mode: #{lock.inspect}"
      end
    end

    def acquire_shared_lock!
      require_open_transaction!("shared lock")
      ActiveRecord::Base.connection.execute("SELECT pg_advisory_xact_lock_shared(#{ADVISORY_LOCK_KEY})")
    end

    # False when any outbox worker is between its final fence check and the end of its send.
    # When true the lock is held to the end of the surrounding transaction.
    def try_exclusive_send_lock!
      require_open_transaction!("send lock")
      ActiveRecord::Base.connection.select_value("SELECT pg_try_advisory_xact_lock(#{SEND_LOCK_KEY})") == true
    end

    def acquire_exclusive_lock!
      require_open_transaction!("exclusive lock")
      ActiveRecord::Base.connection.execute("SELECT pg_advisory_xact_lock(#{ADVISORY_LOCK_KEY})")
    end

    def fence_for(lock: nil)
      sql_lock = normalize_lock!(lock)
      if sql_lock
        require_open_transaction!("lock #{sql_lock}")
        if sql_lock == "FOR SHARE"
          acquire_shared_lock!
        elsif sql_lock == "FOR UPDATE"
          acquire_exclusive_lock!
        end
      end

      scope = PayrollPeriodOwnershipFence.where(id: PayrollPeriodOwnershipFence::SINGLETON_ID)
      scope = scope.lock(sql_lock) if sql_lock
      scope.first
    end

    def ownership_for(work_date: nil, start_date: nil, end_date: nil, period: nil, fence: :load)
      fence = fence_for if fence == :load
      return :unconfigured unless fence

      effective_on = fence.native_effective_on
      if period
        start_date = period.start_date
        end_date = period.end_date
      end

      if start_date || end_date
        raise ArgumentError, "Give both start_date and end_date" if start_date.nil? || end_date.nil?

        return :legacy if end_date < effective_on
        return :native if start_date >= effective_on

        :boundary_overlap
      elsif work_date
        work_date < effective_on ? :legacy : :native
      else
        raise ArgumentError, "Give a work_date, period, or start_date/end_date range"
      end
    end

    # Validates a requested lock mode and its transaction before a caller may
    # return early for missing dates, so the guarantee holds for every input.
    def validate_lock_request!(lock)
      sql_lock = normalize_lock!(lock)
      require_open_transaction!("lock #{sql_lock}") if sql_lock
    end

    def work_date_fenced?(work_date:, lock: "FOR SHARE")
      validate_lock_request!(lock)
      return false if work_date.blank?

      fence = fence_for(lock: lock)
      return false unless fence&.enforcing?

      ownership_for(work_date: work_date.to_date, fence: fence) != :legacy
    end

    def period_fenced?(start_date: nil, end_date: nil, period: nil, lock: "FOR SHARE")
      validate_lock_request!(lock)
      fence = fence_for(lock: lock)
      return false unless fence&.enforcing?

      ownership_for(start_date: start_date, end_date: end_date, period: period, fence: fence) != :legacy
    end

    def require_work_date_writable!(work_date:, lock: "FOR SHARE")
      require_work_dates_writable!(work_dates: [ work_date ], lock: lock)
    end

    def require_work_dates_writable!(work_dates:, lock: "FOR SHARE")
      validate_lock_request!(lock)
      dates = Array(work_dates).compact.map(&:to_date).uniq
      return if dates.empty?

      fence = fence_for(lock: lock)
      return unless fence&.enforcing?

      blocked_date = dates.find { |date| ownership_for(work_date: date, fence: fence) != :legacy }
      return unless blocked_date

      raise PeriodOwnedByNative.new(
        "Native Cornerstone Payroll timekeeping owns #{blocked_date.iso8601} and later dates, so AIRE cannot modify this shift.",
        details: {
          ownership: "native",
          state: fence.state,
          activation_generation: fence.activation_generation,
          native_effective_on: fence.native_effective_on.iso8601,
          work_date: blocked_date.iso8601
        }
      )
    end

    def require_period_writable!(start_date: nil, end_date: nil, period: nil, lock: "FOR SHARE")
      if period
        start_date = period.start_date
        end_date = period.end_date
      end
      validate_lock_request!(lock)
      return if start_date.nil? || end_date.nil?

      fence = fence_for(lock: lock)
      return unless fence&.enforcing?

      ownership = ownership_for(start_date: start_date.to_date, end_date: end_date.to_date, fence: fence)
      return if ownership == :legacy

      message = if ownership == :boundary_overlap
        "This pay period spans #{fence.native_effective_on.iso8601}, when native Cornerstone Payroll timekeeping takes over, so AIRE cannot modify or finalize it."
      else
        "Native Cornerstone Payroll timekeeping owns pay periods on or after #{fence.native_effective_on.iso8601}, so AIRE cannot modify or finalize this period."
      end

      raise PeriodOwnedByNative.new(
        message,
        details: {
          ownership: ownership.to_s,
          state: fence.state,
          activation_generation: fence.activation_generation,
          native_effective_on: fence.native_effective_on.iso8601,
          start_date: start_date.to_date.iso8601,
          end_date: end_date.to_date.iso8601
        }
      )
    end
  end
end
