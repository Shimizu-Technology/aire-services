# frozen_string_literal: true

require "net/http"
require "resolv"

module Payroll
  class OutboxDispatcher
    include RetrySchedule

    OPEN_TIMEOUT = 5
    READ_TIMEOUT = 10
    WRITE_TIMEOUT = 10
    CLAIM_TIMEOUT = 1.minute
    # A best-effort bound, not a guarantee: the three socket timeouts are per operation, not a total request
    # deadline, so a call can outlast their sum. A send is only started while its claim is younger than
    # MAX_CLAIM_AGE_BEFORE_SEND; what actually keeps activation from racing a send is the send lock plus the
    # durable SEND_STARTED record below, not this window.
    SEND_BUDGET = (OPEN_TIMEOUT + WRITE_TIMEOUT + READ_TIMEOUT).seconds
    MAX_CLAIM_AGE_BEFORE_SEND = CLAIM_TIMEOUT - SEND_BUDGET
    # Durable send ledger (audit rows), written only for sends that can be post-boundary. SEND_STARTED is
    # committed under the send lock, on the backend that holds it, immediately before the HTTP call, and
    # survives a lost database session. Every attempt that ends records SEND_RESOLVED for its own attempt
    # number with a `resolution`: delivered, refused (4xx), not_sent (a failure before the request left)
    # or ambiguous (a timeout after sending, a reset, a 5xx). An ambiguous attempt still counts until the
    # event is delivered; an attempt with no SEND_RESOLVED at all (still running, or its worker died)
    # counts until it resolves or an operator reconciles it (OutboxSendReconciliation), even once another
    # attempt has delivered the event.
    SEND_STARTED = "payroll_outbox_event.send_started"
    SEND_RESOLVED = "payroll_outbox_event.send_resolved"
    # A resolution that does not prove the request is over at Cornerstone; it ends when the event is delivered.
    AMBIGUOUS_RESOLUTION = "ambiguous"
    ENQUEUE_RESERVATION_TIMEOUT = 5.minutes
    DELIVERY_BATCH_SIZE = 100

    class ConfigurationError < StandardError; end
    # The send lock's database session was lost (a reconnect replaced it), so activation may have committed.
    class SendLockLost < StandardError; end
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

      response = with_send_lock(event) do |lock_connection|
        # The ledger is for sends that can be post-boundary; a finalized-batch event
        # of an ended period takes the lock only so a lock reopen can wait for it.
        guarded = !lock_connection.nil? && @post_boundary
        # Re-checked under the send lock: the claim may have gone stale, or activation may have committed
        # while this worker waited. Past this point activation cannot commit until the call below ends.
        next claim_expired_result(event) if current_time > @claimed_at + MAX_CLAIM_AGE_BEFORE_SEND
        next fenced_result(event) if PeriodOwnershipFence.period_fenced?(period: event.payroll_calendar_period, lock: nil)
        # A lock reopen that committed while this worker waited marked the event superseded
        # (Payroll::LockReopen holds the send lock exclusively while it does).
        if PayrollOutboxEvent.uncached { PayrollOutboxEvent.where(id: event.id).pick(:delivery_status) } == "superseded"
          next { event_id: event.event_id, status: "superseded" }
        end

        uri = endpoint_uri
        headers = request_headers(event)
        record_send_started!(event, lock_connection) if guarded
        if lock_connection
          # A statement since the checks above may have reconnected silently: send only from the backend
          # that still holds the lock, so the checks above still stand.
          begin
            verify_send_lock!(lock_connection)
          rescue StandardError
            resolve_send!(event, "not_sent") if guarded
            raise
          end
        end
        begin
          http_response = client.call(uri, event.payload, headers)
        rescue StandardError => e
          resolve_send!(event, failure_resolution(e)) if guarded
          raise
        end
        resolve_send!(event, response_resolution(http_response)) if guarded
        http_response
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
        return { event_id: event.event_id, status: "superseded" } if event.delivery_status == "superseded"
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
    # sends skip it (and yield nil), unless they carry a finalized batch: those hold it so that
    # Payroll::LockReopen can be sure none is in flight, without writing the send ledger. The lock is released if the session dies, so it is not the only
    # protection: see SEND_STARTED. The backend that took the lock is remembered, because a reconnect
    # keeps the same connection object but starts a new session that holds no lock.
    def with_send_lock(event)
      # Read the clock once: the decision holds for this whole send.
      @post_boundary = post_boundary_possible?(event)
      return yield(nil) unless @post_boundary || finalized_batch_event?(event)

      ActiveRecord::Base.connection_pool.with_connection do |connection|
        begin
          # One statement, so the PID is the session that was granted the lock. Lock statements bypass the
          # query cache (here, in verify_send_lock! and release_send_lock!): each must reach PostgreSQL.
          @send_lock_pid = connection.uncached do
            connection.select_value("SELECT pg_backend_pid() FROM pg_advisory_lock_shared(#{PeriodOwnershipFence::SEND_LOCK_KEY}) AS locked")
          end
          yield(connection)
        ensure
          release_send_lock!(connection)
        end
      end
    end

    def post_boundary_possible?(event)
      period = event.payroll_calendar_period
      period.present? && period.end_date >= current_time.in_time_zone(PayrollCalendarPeriod::BUSINESS_TIME_ZONE).to_date
    end

    def finalized_batch_event?(event)
      event.payload.is_a?(Hash) && event.payload.dig("payroll_batch", "id").present?
    end

    # Raises SendLockLost unless this connection is still the session that took the send lock and that
    # session still holds it. A silent reconnect (Rails retries BEGIN and some reads) changes the backend.
    def verify_send_lock!(connection)
      pid, held = connection.uncached { connection.select_rows(<<~SQL.squish).first }
        SELECT pg_backend_pid(), EXISTS (
          SELECT 1 FROM pg_locks
          WHERE pid = pg_backend_pid() AND locktype = 'advisory' AND granted AND mode = 'ShareLock'
            AND database = (SELECT oid FROM pg_database WHERE datname = current_database())
            AND classid = 0 AND objid = #{PeriodOwnershipFence::SEND_LOCK_KEY} AND objsubid = 1
        )
      SQL
      return if @send_lock_pid && pid == @send_lock_pid && held

      raise SendLockLost, "The outbox send lock's database session was lost; nothing was sent"
    end

    # Unlock on the same connection. If it cannot be confirmed (the call raised, or the server says this
    # session did not hold the lock) the connection is discarded, so a stray lock can never outlive it.
    def release_send_lock!(connection)
      released = connection.uncached { connection.select_value("SELECT pg_advisory_unlock_shared(#{PeriodOwnershipFence::SEND_LOCK_KEY})") }
      discard_connection(connection) unless released == true
    rescue StandardError
      discard_connection(connection)
    end

    def discard_connection(connection)
      connection.disconnect!
    rescue StandardError => e
      Rails.logger.error("Outbox send lock connection could not be discarded: #{e.class}")
    end

    # Commits SEND_STARTED in one transaction on the lock connection, and checks the lock after the insert:
    # once a transaction has written, Rails never retries it on a new session, so a passing check proves
    # BEGIN, the insert and the check all ran on the backend that holds the lock. Otherwise it rolls back.
    def record_send_started!(event, connection)
      raise SendLockLost, "The audit log is not on the send lock connection" unless AuditLog.connection_pool.active_connection.equal?(connection)

      connection.transaction(requires_new: true) do
        record_send_ledger!(SEND_STARTED, event)
        verify_send_lock!(connection)
      end
    end

    def resolve_send!(event, resolution)
      record_send_ledger!(SEND_RESOLVED, event, resolution: resolution)
    rescue StandardError => e
      # Left unresolved on purpose: activation keeps refusing until this attempt is reconciled.
      Rails.logger.error("Outbox send could not be marked resolved: #{e.class}")
    end

    def record_send_ledger!(action, event, resolution: nil)
      AuditLog.record!(
        action: action, actor: nil, actor_kind: "system", source: "system", event_category: "integration",
        auditable: event, mark_domain_recorded: false,
        metadata: { event_id: event.event_id, attempt: event.delivery_attempts, claimed_at: @claimed_at&.iso8601(6), resolution: resolution }.compact
      )
    end

    def response_resolution(http_response)
      case Integer(http_response.code)
      when 200..299 then "delivered"
      when 400..499 then "refused"
      else AMBIGUOUS_RESOLUTION
      end
    rescue ArgumentError, TypeError
      AMBIGUOUS_RESOLUTION
    end

    # Failures that prove the request never reached Cornerstone, or that it refused it. A timeout after
    # sending, a reset, EOF or a 5xx may have been applied, so those are ambiguous.
    def failure_resolution(error)
      case error
      when ConfigurationError, Net::OpenTimeout, Errno::ECONNREFUSED, Errno::EHOSTUNREACH, Errno::ENETUNREACH,
           SocketError, Resolv::ResolvError
        "not_sent"
      when DeliveryError then error.response_status.to_i.between?(400, 499) ? "refused" : AMBIGUOUS_RESOLUTION
      else AMBIGUOUS_RESOLUTION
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
        # A reopen replaced the batch while this send was in flight. Cornerstone refuses the
        # replaced batch; the event stays superseded so it is never sent again.
        return { event_id: event.event_id, status: "superseded", response_status: status } if event.delivery_status == "superseded"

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
        return if event.delivery_status.in?(%w[delivered superseded])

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
