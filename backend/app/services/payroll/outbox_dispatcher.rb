# frozen_string_literal: true

require "net/http"

module Payroll
  class OutboxDispatcher
    include RetrySchedule

    OPEN_TIMEOUT = 5
    READ_TIMEOUT = 10
    WRITE_TIMEOUT = 10
    CLAIM_TIMEOUT = 1.minute
    # Worst-case HTTP time (connect, write, read). A send may only begin while it can still
    # finish inside CLAIM_TIMEOUT, which fence activation relies on to treat older claims as resolved.
    SEND_BUDGET = (OPEN_TIMEOUT + WRITE_TIMEOUT + READ_TIMEOUT).seconds
    MAX_CLAIM_AGE_BEFORE_SEND = CLAIM_TIMEOUT - SEND_BUDGET
    ENQUEUE_RESERVATION_TIMEOUT = 5.minutes
    DELIVERY_BATCH_SIZE = 100

    class ConfigurationError < StandardError; end
    class DeliveryError < StandardError
      attr_reader :response_status

      def initialize(message, response_status: nil)
        @response_status = response_status
        super(message)
      end
    end

    class << self
      def call_due(now: Time.current, enqueue: nil)
        return [] unless ConnectedPayrollMode.enabled?
        enqueue ||= ->(event_id) { PayrollOutboxDeliveryJob.perform_later(event_id) }
        event_ids = StagingQuarantine.excluding(PayrollOutboxEvent.due_at(now)).order(:occurred_at, :id).limit(DELIVERY_BATCH_SIZE).pluck(:id)
        event_ids.filter_map do |event_id|
          reservation_until = reserve_for_enqueue(event_id, now)
          next unless reservation_until

          begin
            enqueue.call(event_id)
            { event_id: event_id, status: "queued" }
          rescue StandardError
            release_enqueue_reservation(event_id, reservation_until)
            raise
          end
        end
      end

      private

      def reserve_for_enqueue(event_id, now)
        PayrollOutboxEvent.transaction do
          event = PayrollOutboxEvent.lock.find(event_id)
          return unless event.delivery_status.in?(%w[pending failed])
          return if event.payroll_calendar_period && PeriodOwnershipFence.period_fenced?(period: event.payroll_calendar_period, lock: "FOR SHARE")
          return if event.next_delivery_attempt_at.present? && event.next_delivery_attempt_at > now
          return if event.delivery_enqueued_until.present? && event.delivery_enqueued_until > now

          reservation_until = now + ENQUEUE_RESERVATION_TIMEOUT
          event.update!(delivery_enqueued_until: reservation_until)
          reservation_until
        end
      rescue ActiveRecord::RecordNotFound
        nil
      end

      def release_enqueue_reservation(event_id, reservation_until)
        PayrollOutboxEvent.where(id: event_id, delivery_enqueued_until: reservation_until)
          .update_all(delivery_enqueued_until: nil, updated_at: Time.current)
      end
    end

    attr_reader :event_id, :now, :env, :client

    # `now` is the clock as of construction (production passes Time.current); `monotonic_clock` lets
    # a spec move time between construction, the claim and the send without touching wall clocks.
    def initialize(event_id:, now: Time.current, env: ENV, client: nil, monotonic_clock: nil)
      @event_id = event_id
      @now = now
      @env = env
      @client = client || method(:post_event)
      @monotonic_clock = monotonic_clock || -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) }
      @constructed_at_monotonic = @monotonic_clock.call
    end

    def call
      return { event_id: event_id, status: "paused" } unless ConnectedPayrollMode.enabled?(env: env)
      return { event_id: event_id, status: "quarantined" } if StagingQuarantine.suppressed?("payroll_outbox_events", event_id)
      event = claim_event!
      return event if event.is_a?(Hash)

      response = with_send_lock(event) do
        # Re-checked under the send lock: the claim may have gone stale, or activation may have committed
        # while this worker waited. Past this point activation cannot commit until the call below ends.
        next claim_expired_result(event) if current_time > @claimed_at + MAX_CLAIM_AGE_BEFORE_SEND
        next fenced_result(event) if PeriodOwnershipFence.period_fenced?(period: event.payroll_calendar_period, lock: nil)

        client.call(endpoint_uri, event.payload, request_headers(event))
      end
      return response if response.is_a?(Hash)

      status = Integer(response.code)
      unless status.between?(200, 299)
        raise DeliveryError.new("Cornerstone returned HTTP #{status}", response_status: status)
      end

      record_delivery!(status)
    rescue StandardError => e
      record_failure!(e) if @attempt_claimed
      { event_id: persisted_event_id, status: "failed", error: e.message }
    end

    private

    def claim_event!
      PayrollOutboxEvent.transaction do
        event = PayrollOutboxEvent.lock.find(event_id)
        return { event_id: event.event_id, status: "delivered" } if event.delivery_status == "delivered"
        if event.payroll_calendar_period && PeriodOwnershipFence.period_fenced?(period: event.payroll_calendar_period, lock: "FOR SHARE")
          return { event_id: event.event_id, status: "fenced", code: PeriodOwnershipFence::NATIVE_OWNED_CODE }
        end
        # Read under the event lock, not at construction: a worker that waited for this lock must
        # not persist a claim that is already old. This persisted value is what fence activation
        # reads, and the send deadline below is measured from this same instant.
        claimed_at = current_time
        return { event_id: event.event_id, status: "skipped" } unless due?(event, at: claimed_at)

        event.update!(
          delivery_attempts: event.delivery_attempts + 1,
          last_delivery_attempt_at: claimed_at,
          next_delivery_attempt_at: claimed_at + CLAIM_TIMEOUT,
          delivery_enqueued_until: nil
        )
        @attempt_claimed = true
        @claimed_at = event.last_delivery_attempt_at
        event
      end
    end

    # Holds the shared send lock on one leased database connection from the final fence check until the
    # send has ended (success, error or timeout), and releases it on that same connection. A period that
    # ended before today (Guam) can never be on or after a boundary that activation accepts, so those
    # sends skip it.
    def with_send_lock(event)
      period = event.payroll_calendar_period
      return yield unless period && period.end_date >= current_time.in_time_zone(PayrollCalendarPeriod::BUSINESS_TIME_ZONE).to_date

      ActiveRecord::Base.connection_pool.with_connection do |connection|
        connection.execute("SELECT pg_advisory_lock_shared(#{PeriodOwnershipFence::SEND_LOCK_KEY})")
        begin
          yield
        ensure
          connection.execute("SELECT pg_advisory_unlock_shared(#{PeriodOwnershipFence::SEND_LOCK_KEY})")
        end
      end
    end

    def fenced_result(event)
      @attempt_claimed = false
      { event_id: event.event_id, status: "fenced", code: PeriodOwnershipFence::NATIVE_OWNED_CODE }
    end

    # `now` advanced by the time this worker has existed: a worker that waited (queue, event lock)
    # before claiming persists the instant it actually claimed, not the instant it was built.
    def current_time
      now + (@monotonic_clock.call - @constructed_at_monotonic)
    end

    # The worker stalled between claiming and sending. The claim stays recorded (the retry
    # backoff is the claim timeout), but nothing is sent: once the persisted claim is older than
    # MAX_CLAIM_AGE_BEFORE_SEND no send can still finish inside CLAIM_TIMEOUT, which is when fence
    # activation stops counting the claim as possibly outstanding.
    def claim_expired_result(event)
      @attempt_claimed = false
      { event_id: event.event_id, status: "claim_expired" }
    end

    def record_delivery!(status)
      PayrollOutboxEvent.transaction do
        event = PayrollOutboxEvent.lock.find(event_id)
        return { event_id: event.event_id, status: "delivered" } if event.delivery_status == "delivered"

        event.update!(
          delivery_status: "delivered",
          next_delivery_attempt_at: nil,
          delivery_enqueued_until: nil,
          delivered_at: now,
          last_response_status: status,
          last_error: nil
        )
        record_delivery_audit!(event)
        { event_id: event.event_id, status: "delivered", response_status: status }
      end
    end

    def due?(event, at: now)
      event.delivery_status.in?(%w[pending failed]) &&
        (event.next_delivery_attempt_at.nil? || event.next_delivery_attempt_at <= at)
    end

    def endpoint_uri
      value = env["CORNERSTONE_PAYROLL_EVENTS_URL"].to_s.strip
      raise ConfigurationError, "CORNERSTONE_PAYROLL_EVENTS_URL is not configured" if value.blank?

      StagingOutboundPolicy.integration!(value, env: env)
      uri = URI.parse(value)
      allowed = uri.is_a?(URI::HTTPS) ||
        (!Rails.env.production? && uri.is_a?(URI::HTTP))
      raise ConfigurationError, "CORNERSTONE_PAYROLL_EVENTS_URL must use HTTPS" unless allowed && uri.host.present?

      uri
    rescue URI::InvalidURIError
      raise ConfigurationError, "CORNERSTONE_PAYROLL_EVENTS_URL is invalid"
    end

    def request_headers(event)
      secret = env["PAYROLL_SHARED_SECRET"].to_s
      raise ConfigurationError, "PAYROLL_SHARED_SECRET is not configured" if secret.blank?

      {
        "Content-Type" => "application/json",
        "Accept" => "application/json",
        "X-Shared-Secret" => secret,
        "Idempotency-Key" => event.event_id
      }
    end

    def post_event(uri, payload, headers)
      request = Net::HTTP::Post.new(uri.request_uri, headers)
      request.body = JSON.generate(payload)
      Net::HTTP.start(
        uri.host,
        uri.port,
        use_ssl: uri.is_a?(URI::HTTPS),
        open_timeout: OPEN_TIMEOUT,
        read_timeout: READ_TIMEOUT,
        write_timeout: WRITE_TIMEOUT
      ) { |http| http.request(request) }
    end

    def record_delivery_audit!(event)
      AuditLog.record!(
        action: "payroll_outbox_event.delivered",
        actor: nil,
        actor_kind: "system",
        source: "system",
        event_category: "integration",
        auditable: event,
        metadata: {
          event_id: event.event_id,
          event_type: event.event_type,
          delivery_attempts: event.delivery_attempts,
          response_status: event.last_response_status,
          delivered_at: event.delivered_at.iso8601
        }
      )
    end

    def record_failure!(error)
      attempts = nil
      public_event_id = nil
      PayrollOutboxEvent.transaction(requires_new: true) do
        event = PayrollOutboxEvent.lock.find(event_id)
        return if event.delivery_status == "delivered"

        attempts = event.delivery_attempts
        public_event_id = event.event_id
        event.update!(
          delivery_status: "failed",
          next_delivery_attempt_at: now + retry_delay(attempts),
          delivery_enqueued_until: nil,
          last_response_status: error.respond_to?(:response_status) ? error.response_status : nil,
          last_error: safe_error(error)
        )
      end
      report_repeated_failure!(
        record_type: "PayrollOutboxEvent",
        record_id: public_event_id,
        attempts: attempts,
        error: error
      )
    rescue ActiveRecord::RecordNotFound
      nil
    end

    def persisted_event_id
      PayrollOutboxEvent.where(id: event_id).pick(:event_id) || event_id
    end
  end
end
