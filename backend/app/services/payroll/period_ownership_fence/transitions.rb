# frozen_string_literal: true

module Payroll
  module PeriodOwnershipFence
    # Serialized state transitions for the AIRE-side dated period ownership fence.
    #
    # Every step acquires the exclusive fence advisory lock plus the singleton
    # fence row FOR UPDATE so concurrent writers wait and observe the committed
    # state. Every applied transition, refusal, and stale-generation retry writes
    # an append-only PayrollPeriodOwnershipFenceEvent and an AuditLog entry.
    class Transitions
      UUID_FORMAT = /\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/
      MAX_GENERATION_JUMP = 5
      EXCLUDED_JUMP_BASELINE_REFUSAL_CODES = %w[
        generation_jump_too_large
        invalid_fence_request
        invalid_effective_date
        source_connection_mismatch
        effective_date_immutable_while_fenced
        stale_fence_generation
      ].freeze
      STEP_EVENT_TYPES = {
        "activate" => %w[activation_applied activation_refused stale_generation_rejected],
        "release" => %w[release_applied release_refused stale_generation_rejected]
      }.freeze
      ACCOUNTABLE_BY_FENCE = %w[
        pending_finalizers
        in_flight_imports
        undelivered_calendar_publications
      ].freeze
      MUST_BE_ZERO = %w[open_shifts in_flight_batches].freeze

      Result = Data.define(:fence, :event, :replayed, :verification)

      def initialize(actor:, now: Time.current, env: ENV)
        @actor = actor
        @now = now
        @env = env
      end

      def activate(request_id:, reason:, external_fence_request:, account_for_in_flight: false, precreated_drafts: 0)
        normalized_request_id = validate_request_id!(request_id)
        normalized_reason = validate_reason!(reason)
        parsed_drafts = PeriodOwnershipFence.validate_draft_count!(precreated_drafts)
        account_flag = parse_account_flag!(account_for_in_flight)
        @request_fingerprint = fingerprint_for(
          "activate", request: raw_hash(external_fence_request),
          account_for_in_flight: account_flag, precreated_drafts: parsed_drafts
        )

        outcome = nil
        ActiveRecord::Base.transaction do
          fence = PeriodOwnershipFence.fence_for(lock: "FOR UPDATE")
          replay = find_replay(normalized_request_id, "activate", fence, incoming: sanitized_hash(external_fence_request))
          if replay
            outcome = replay
            next
          end

          outcome = apply_activation(
            fence: fence,
            request_id: normalized_request_id,
            reason: normalized_reason,
            raw_request: external_fence_request,
            account_for_in_flight: account_flag,
            precreated_drafts: parsed_drafts
          )
        end

        raise outcome if outcome.is_a?(Error)

        outcome
      end

      def release(request_id:, reason:, external_release:)
        normalized_request_id = validate_request_id!(request_id)
        normalized_reason = validate_reason!(reason)
        @request_fingerprint = fingerprint_for("release", request: raw_hash(external_release))

        outcome = nil
        ActiveRecord::Base.transaction do
          fence = PeriodOwnershipFence.fence_for(lock: "FOR UPDATE")
          replay = find_replay(normalized_request_id, "release", fence, incoming: sanitized_hash(external_release))
          if replay
            outcome = replay
            next
          end

          outcome = apply_release(
            fence: fence,
            request_id: normalized_request_id,
            reason: normalized_reason,
            raw_release: external_release
          )
        end

        raise outcome if outcome.is_a?(Error)

        outcome
      end

      private

      attr_reader :actor, :now, :env

      def apply_activation(fence:, request_id:, reason:, raw_request:, account_for_in_flight:, precreated_drafts:)
        parsed = parse_activation_request(raw_request)
        if parsed.is_a?(Error)
          return record_refusal(
            fence: fence,
            step: "activate",
            event_type: "activation_refused",
            error: parsed,
            request_id: request_id,
            reason: reason,
            payload: sanitized_hash(raw_request)
          )
        end

        if fence && parsed[:activation_generation] <= fence.activation_generation
          error = Error.new(
            "stale_fence_generation",
            "This activation request belongs to an earlier or already-applied generation.",
            status: :conflict,
            details: { current_generation: fence.activation_generation, request_generation: parsed[:activation_generation] }
          )
          return record_refusal(
            fence: fence,
            step: "activate",
            event_type: "stale_generation_rejected",
            error: error,
            request_id: request_id,
            reason: reason,
            activation_generation: parsed[:activation_generation],
            native_effective_on: parsed[:native_effective_on],
            source_connection_uuid: parsed[:source_connection_uuid],
            fence_nonce: parsed[:fence_nonce],
            payload: parsed.except(:native_effective_on).merge("native_effective_on" => parsed[:native_effective_on].iso8601)
          )
        end

        current_generation = fence ? fence.activation_generation : 0
        baseline_generation = generation_jump_baseline(
          fence: fence,
          source_connection_uuid: parsed[:source_connection_uuid]
        )
        if parsed[:activation_generation] > baseline_generation + MAX_GENERATION_JUMP
          error = Error.new(
            "generation_jump_too_large",
            "activation_generation cannot jump more than #{MAX_GENERATION_JUMP} above the generation baseline (#{baseline_generation}).",
            status: :unprocessable_entity,
            details: {
              current_generation: current_generation,
              baseline_generation: baseline_generation,
              request_generation: parsed[:activation_generation],
              max_generation_jump: MAX_GENERATION_JUMP
            }
          )
          return record_refusal(
            fence: fence,
            step: "activate",
            event_type: "activation_refused",
            error: error,
            request_id: request_id,
            reason: reason,
            activation_generation: parsed[:activation_generation],
            native_effective_on: parsed[:native_effective_on],
            source_connection_uuid: parsed[:source_connection_uuid],
            fence_nonce: parsed[:fence_nonce],
            payload: parsed.except(:native_effective_on).merge("native_effective_on" => parsed[:native_effective_on].iso8601)
          )
        end

        if fence&.fenced?
          if parsed[:native_effective_on] != fence.native_effective_on
            error = Error.new(
              "effective_date_immutable_while_fenced",
              "The native effective date cannot change while AIRE is fenced. Apply a verified release first.",
              status: :conflict,
              details: {
                current_native_effective_on: fence.native_effective_on.iso8601,
                requested_native_effective_on: parsed[:native_effective_on].iso8601
              }
            )
            return record_refusal(
              fence: fence, step: "activate", event_type: "activation_refused", error: error,
              request_id: request_id, reason: reason,
              activation_generation: parsed[:activation_generation],
              native_effective_on: parsed[:native_effective_on],
              source_connection_uuid: parsed[:source_connection_uuid],
              fence_nonce: parsed[:fence_nonce]
            )
          end
          if parsed[:source_connection_uuid] != fence.source_connection_uuid
            error = Error.new(
              "source_connection_mismatch",
              "The source_connection_uuid does not match AIRE's active fence.",
              status: :conflict
            )
            return record_refusal(
              fence: fence, step: "activate", event_type: "activation_refused", error: error,
              request_id: request_id, reason: reason,
              activation_generation: parsed[:activation_generation],
              native_effective_on: parsed[:native_effective_on],
              source_connection_uuid: parsed[:source_connection_uuid],
              fence_nonce: parsed[:fence_nonce]
            )
          end
        end

        # Date rules come first: a request the runbook excludes from the generation
        # baseline must not advance it just because the secret is also missing.
        date_error = validate_effective_date(parsed[:native_effective_on])
        if date_error
          return record_refusal(
            fence: fence, step: "activate", event_type: "activation_refused", error: date_error,
            request_id: request_id, reason: reason,
            activation_generation: parsed[:activation_generation],
            native_effective_on: parsed[:native_effective_on],
            source_connection_uuid: parsed[:source_connection_uuid],
            fence_nonce: parsed[:fence_nonce]
          )
        end

        # Verify shared secret is configured before writing or mutating state.
        begin
          Proof.resolve_shared_secret!(env: env)
        rescue Error => e
          return record_refusal(
            fence: fence, step: "activate", event_type: "activation_refused", error: e,
            request_id: request_id, reason: reason,
            activation_generation: parsed[:activation_generation],
            native_effective_on: parsed[:native_effective_on],
            source_connection_uuid: parsed[:source_connection_uuid],
            fence_nonce: parsed[:fence_nonce]
          )
        end

        observed = Inventory.snapshot(
          native_effective_on: parsed[:native_effective_on],
          precreated_drafts: precreated_drafts,
          now: now
        )
        in_flight_accounting, unaccounted = evaluate_in_flight(observed, account_for_in_flight: account_for_in_flight)
        if unaccounted.any?
          error = Error.new(
            "external_in_flight_unaccounted",
            "AIRE has unaccounted in-flight work on or after #{parsed[:native_effective_on].iso8601}.",
            status: :conflict,
            details: {
              unaccounted_categories: unaccounted,
              in_flight: in_flight_accounting
            }
          )
          return record_refusal(
            fence: fence, step: "activate", event_type: "activation_refused", error: error,
            request_id: request_id, reason: reason,
            activation_generation: parsed[:activation_generation],
            native_effective_on: parsed[:native_effective_on],
            source_connection_uuid: parsed[:source_connection_uuid],
            fence_nonce: parsed[:fence_nonce],
            in_flight_inventory: in_flight_accounting
          )
        end

        # Local guard: refuse fencing if ANY time entry (finished, pending, approved,
        # denied, or open) already exists on or after native_effective_on so hours
        # cannot be orphaned between AIRE and Cornerstone Payroll.
        post_boundary_count = Inventory.post_boundary_time_entries_count(parsed[:native_effective_on])
        if post_boundary_count.positive?
          sample_ids = Inventory.post_boundary_time_entry_ids(parsed[:native_effective_on])
          error = Error.new(
            "post_boundary_time_exists",
            "AIRE already has #{post_boundary_count} time #{post_boundary_count == 1 ? 'entry' : 'entries'} on or after #{parsed[:native_effective_on].iso8601}. Resolve them or choose a later boundary before fencing.",
            status: :conflict,
            details: {
              post_boundary_time_entries: post_boundary_count,
              time_entry_ids: sample_ids
            }
          )
          return record_refusal(
            fence: fence, step: "activate", event_type: "activation_refused", error: error,
            request_id: request_id, reason: reason,
            activation_generation: parsed[:activation_generation],
            native_effective_on: parsed[:native_effective_on],
            source_connection_uuid: parsed[:source_connection_uuid],
            fence_nonce: parsed[:fence_nonce],
            payload: {
              "post_boundary_time_entries" => post_boundary_count,
              "time_entry_ids" => sample_ids
            },
            in_flight_inventory: in_flight_accounting
          )
        end

        # Completion guard: a worker that passed its final check holds the send lock until its HTTP call
        # ends, however long that takes. Holding it here also stops a new send from starting before this
        # transaction commits; that worker then re-reads the fence and refuses. Taken BEFORE the ledger
        # read below: a worker that records SEND_STARTED under the shared lock and then loses its session
        # releases the lock only after its row is committed, so once this lock is ours every such row is
        # visible to the read that follows. Reading the ledger first could miss one written in between.
        unless PeriodOwnershipFence.try_exclusive_send_lock!
          error = Error.new(
            "post_boundary_delivery_in_flight",
            "AIRE is sending a finalized-batch event to Cornerstone Payroll right now. Once the delivery finishes, retry with a new request_id (the same request_id replays this refusal).",
            status: :conflict,
            details: { reason: "send_in_progress" }
          )
          return record_refusal(
            fence: fence, step: "activate", event_type: "activation_refused", error: error,
            request_id: request_id, reason: reason,
            activation_generation: parsed[:activation_generation],
            native_effective_on: parsed[:native_effective_on],
            source_connection_uuid: parsed[:source_connection_uuid],
            fence_nonce: parsed[:fence_nonce],
            in_flight_inventory: in_flight_accounting
          )
        end

        # Local guard (read with the send lock already held): a delivery worker may have claimed a post-boundary finalized-batch
        # event before the fence and still be sending it. Accounting for the pending
        # event would not stop that send, so wait until the attempt resolves.
        outstanding_sends = Inventory.outbox_sends_possibly_outstanding_count(parsed[:native_effective_on], now: now)
        if outstanding_sends.positive?
          error = Error.new(
            "post_boundary_delivery_in_flight",
            "AIRE may still be sending #{outstanding_sends} finalized-batch #{outstanding_sends == 1 ? 'event' : 'events'} for pay periods on or after #{parsed[:native_effective_on].iso8601}. Once every attempt has finished (or been reconciled), retry with a new request_id (the same request_id replays this refusal).",
            status: :conflict,
            details: { outstanding_sends: outstanding_sends }
          )
          return record_refusal(
            fence: fence, step: "activate", event_type: "activation_refused", error: error,
            request_id: request_id, reason: reason,
            activation_generation: parsed[:activation_generation],
            native_effective_on: parsed[:native_effective_on],
            source_connection_uuid: parsed[:source_connection_uuid],
            fence_nonce: parsed[:fence_nonce],
            in_flight_inventory: in_flight_accounting
          )
        end

        # Durably invalidate active post-boundary summary exports when accounting for them.
        if account_for_in_flight && observed["in_flight_imports"].positive?
          invalidate_post_boundary_exports!(parsed[:native_effective_on], reason)
        end

        fenced_at = now.utc
        accounted_at = now.utc
        from_state = fence ? fence.state : "unconfigured"

        # Compute proof checksum deterministically before saving so DB check constraints pass on INSERT/UPDATE.
        candidate_fence = fence || PayrollPeriodOwnershipFence.new(id: PayrollPeriodOwnershipFence::SINGLETON_ID)
        candidate_fence.assign_attributes(
          source_key: SOURCE_KEY,
          source_connection_uuid: parsed[:source_connection_uuid],
          state: "fenced",
          native_effective_on: parsed[:native_effective_on],
          activation_generation: parsed[:activation_generation],
          fence_nonce: parsed[:fence_nonce],
          fenced_at: fenced_at,
          accounted_at: accounted_at,
          in_flight_accounting: in_flight_accounting,
          updated_by_user: actor
        )
        verification = Proof.build_activation_verification(fence: candidate_fence, env: env)
        candidate_fence.proof_checksum = verification.fetch("checksum")
        candidate_fence.save!

        event = record_event!(
          fence: candidate_fence,
          step: "activate",
          event_type: "activation_applied",
          outcome: "applied",
          refusal_code: nil,
          from_state: from_state,
          to_state: candidate_fence.state,
          source_connection_uuid: candidate_fence.source_connection_uuid,
          activation_generation: candidate_fence.activation_generation,
          native_effective_on: candidate_fence.native_effective_on,
          fence_nonce: candidate_fence.fence_nonce,
          request_id: request_id,
          proof_checksum: verification.fetch("checksum"),
          payload: verification.except("signature"),
          in_flight_inventory: in_flight_accounting,
          reason: reason
        )

        Result.new(fence: candidate_fence, event: event, replayed: false, verification: verification)
      end

      def apply_release(fence:, request_id:, reason:, raw_release:)
        unless fence
          error = Error.new(
            "fence_not_configured",
            "No period ownership fence is configured on this AIRE installation.",
            status: :conflict
          )
          return record_refusal(
            fence: nil, step: "release", event_type: "release_refused", error: error,
            request_id: request_id, reason: reason,
            payload: sanitized_hash(raw_release)
          )
        end

        verified = begin
          Proof.verify_release!(raw_release, fence: fence, now: now, env: env)
        rescue Error => e
          event_type = e.code == "stale_fence_generation" ? "stale_generation_rejected" : "release_refused"
          raw_hash = sanitized_hash(raw_release)
          raw_generation = raw_hash["activation_generation"]
          safe_generation = raw_generation.is_a?(Integer) && raw_generation.between?(0, MAX_GENERATION) ? raw_generation : fence.activation_generation
          return record_refusal(
            fence: fence,
            step: "release",
            event_type: event_type,
            error: e,
            request_id: request_id,
            reason: reason,
            activation_generation: safe_generation,
            native_effective_on: fence.native_effective_on,
            source_connection_uuid: fence.source_connection_uuid,
            fence_nonce: raw_hash["fence_nonce"].to_s.presence,
            payload: raw_hash
          )
        end

        unless fence.fenced?
          error = Error.new(
            "fence_not_active",
            "The period ownership fence is already open for legacy AIRE writes.",
            status: :conflict,
            details: { state: fence.state, activation_generation: fence.activation_generation }
          )
          return record_refusal(
            fence: fence, step: "release", event_type: "release_refused", error: error,
            request_id: request_id, reason: reason,
            activation_generation: verified[:activation_generation],
            native_effective_on: fence.native_effective_on,
            source_connection_uuid: fence.source_connection_uuid,
            fence_nonce: verified[:fence_nonce],
            payload: verified[:release]
          )
        end

        from_state = fence.state
        fence.update!(
          state: "legacy_open",
          activation_generation: verified[:activation_generation],
          fence_nonce: verified[:fence_nonce],
          released_at: verified[:released_at].utc,
          release_checksum: verified[:checksum],
          updated_by_user: actor
        )

        event = record_event!(
          fence: fence,
          step: "release",
          event_type: "release_applied",
          outcome: "applied",
          refusal_code: nil,
          from_state: from_state,
          to_state: fence.state,
          source_connection_uuid: fence.source_connection_uuid,
          activation_generation: fence.activation_generation,
          native_effective_on: fence.native_effective_on,
          fence_nonce: fence.fence_nonce,
          request_id: request_id,
          proof_checksum: verified[:checksum],
          payload: verified[:release],
          in_flight_inventory: {},
          reason: reason
        )

        Result.new(fence: fence, event: event, replayed: false, verification: nil)
      end

      def parse_activation_request(raw)
        hash = raw.respond_to?(:to_unsafe_h) ? raw.to_unsafe_h : raw
        unless hash.is_a?(Hash)
          return Error.new("invalid_fence_request", "Send Cornerstone Payroll's external_fence_request object.")
        end

        req = hash.deep_stringify_keys
        unless req["contract_version"] == CONTRACT_VERSION && req["direction"] == Proof::ACTIVATE_DIRECTION
          return Error.new("invalid_fence_request", "The fence request must be contract_version #{CONTRACT_VERSION} with direction activate_native.")
        end
        unless req["source_key"] == SOURCE_KEY
          return Error.new("invalid_fence_request", "The fence request must target source_key #{SOURCE_KEY}.")
        end

        connection_uuid = req["source_connection_uuid"].to_s.strip.downcase
        unless connection_uuid.match?(UUID_FORMAT)
          return Error.new("invalid_fence_request", "source_connection_uuid must be a valid UUID.")
        end

        generation = req["activation_generation"]
        unless generation.is_a?(Integer) && generation.between?(1, MAX_GENERATION)
          return Error.new("invalid_fence_request", "activation_generation must be an integer between 1 and #{MAX_GENERATION}.")
        end

        nonce = req["fence_nonce"].to_s.strip.downcase
        unless nonce.match?(Proof::NONCE_FORMAT)
          return Error.new("invalid_fence_request", "fence_nonce must be a 32 to 64 character lowercase hex string.")
        end

        effective_raw = req["native_effective_on"].to_s
        unless effective_raw.match?(/\A\d{4}-\d{2}-\d{2}\z/)
          return Error.new("invalid_effective_date", "native_effective_on must use YYYY-MM-DD.")
        end
        effective_on = Date.iso8601(effective_raw)

        if req.key?("required_in_flight_categories")
          categories = Array(req["required_in_flight_categories"]).map(&:to_s)
          missing = Proof::IN_FLIGHT_CATEGORIES - categories
          if missing.any?
            return Error.new("invalid_fence_request", "required_in_flight_categories is missing: #{missing.join(', ')}.")
          end
        end

        {
          contract_version: CONTRACT_VERSION,
          direction: Proof::ACTIVATE_DIRECTION,
          source_key: SOURCE_KEY,
          source_connection_uuid: connection_uuid,
          native_effective_on: effective_on,
          activation_generation: generation,
          fence_nonce: nonce
        }
      rescue Date::Error
        Error.new("invalid_effective_date", "native_effective_on must be a valid calendar date.")
      end

      def validate_effective_date(effective_on)
        today = now.in_time_zone(PayrollCalendarPeriod::BUSINESS_TIME_ZONE).to_date
        if effective_on < today
          return Error.new("invalid_effective_date", "Choose today or a later Guam date for native_effective_on.")
        end
        unless PayrollPeriodOwnershipFence::SEMIMONTHLY_DAYS.include?(effective_on.day)
          return Error.new(
            "invalid_effective_date",
            "native_effective_on must be the 1st or 16th of a month for aire_services."
          )
        end

        spanning = Inventory.boundary_spanning_periods(effective_on)
        return if spanning[:calendar_period_ids].empty? && spanning[:payroll_batch_ids].empty?

        Error.new(
          "boundary_overlaps_pay_period",
          "An existing AIRE pay period or batch spans #{effective_on.iso8601}. Choose a clean period boundary.",
          status: :conflict,
          details: spanning
        )
      end

      def evaluate_in_flight(observed, account_for_in_flight:)
        unaccounted = []
        accounting = Proof::IN_FLIGHT_CATEGORIES.each_with_object({}) do |category, result|
          count = observed.fetch(category, 0).to_i
          accounted = if count.zero?
            0
          elsif category == "precreated_drafts"
            # Precreated Payroll drafts are pinned by the AIRE fence: AIRE cannot claim them.
            count
          elsif ACCOUNTABLE_BY_FENCE.include?(category) && account_for_in_flight
            count
          else
            0
          end
          unaccounted << category unless accounted == count
          result[category] = { "observed" => count, "accounted" => accounted }
        end
        [ accounting, unaccounted ]
      end

      def invalidate_post_boundary_exports!(effective_on, reason)
        Inventory.active_summary_exports_scope(effective_on).find_each do |export|
          export.update!(
            state: "stale",
            stale_at: now,
            stale_reason: "Period ownership fenced from #{effective_on.iso8601} by #{actor.full_name}: #{reason}"
          )
        end
      end

      def find_replay(request_id, step, fence, incoming: {})
        existing = PayrollPeriodOwnershipFenceEvent.find_by(request_id: request_id)
        return nil unless existing

        unless STEP_EVENT_TYPES.fetch(step).include?(existing.event_type) && recorded_step_for(existing) == step
          return Error.new(
            "request_reused",
            "That request_id was already used for another fence operation.",
            status: :conflict
          )
        end

        if replay_mismatch?(existing, incoming)
          return Error.new(
            "request_reused",
            "That request_id was already used with different fence parameters.",
            status: :conflict
          )
        end

        if existing.outcome == "refused"
          status = %w[
            stale_fence_generation boundary_overlaps_pay_period external_in_flight_unaccounted
            post_boundary_time_exists effective_date_immutable_while_fenced source_connection_mismatch
            fence_not_configured fence_not_active post_boundary_delivery_in_flight
          ].include?(existing.refusal_code) ? :conflict : :unprocessable_entity
          return Error.new(
            existing.refusal_code,
            "This request_id was previously refused (#{existing.refusal_code}).",
            status: status,
            details: { replayed_refusal: true, event_id: existing.id }
          )
        end

        # Replay contract: the stored event holds only the proof's checksum, never its signature,
        # so the signed proof is re-derived from the CURRENT fence row (same inputs, same secret,
        # deterministic) and only while the fence is still fenced at the event's generation.
        # Rotating the shared secret between the original call and a replay therefore yields a
        # proof signed with the new secret. Nothing historical is stored or re-signed.
        # A replay returns the ORIGINAL event with the CURRENT singleton fence. After a later
        # transition (for example a release after this activation) the two describe different
        # states by design: `event` is what this request_id did, `fence` is where AIRE is now.
        # The signed proof is rebuilt only while that same generation is still fenced.
        verification = if step == "activate" && fence&.fenced? && fence.activation_generation == existing.activation_generation
          Proof.build_activation_verification(fence: fence, env: env)
        end
        Result.new(fence: fence, event: existing, replayed: true, verification: verification)
      end

      # A stored fingerprint of the whole submitted operation decides replay. Events
      # recorded without one fall back to comparing generation and date.
      def replay_mismatch?(existing, incoming)
        stored = existing.payload.is_a?(Hash) ? existing.payload["request_fingerprint"] : nil
        return stored != @request_fingerprint if stored.present?

        incoming_gen = incoming["activation_generation"]
        incoming_date = incoming["native_effective_on"]
        (incoming_gen.is_a?(Integer) && existing.activation_generation != incoming_gen) ||
          (incoming_date.present? && existing.native_effective_on.present? && existing.native_effective_on.iso8601 != incoming_date.to_s)
      end

      def recorded_step_for(event)
        explicit_step = event.payload.is_a?(Hash) ? event.payload["step"].presence : nil
        return explicit_step if explicit_step

        case event.event_type
        when "activation_applied", "activation_refused"
          "activate"
        when "release_applied", "release_refused"
          "release"
        else
          case event.payload.is_a?(Hash) ? event.payload["direction"] : nil
          when Proof::ACTIVATE_DIRECTION then "activate"
          when Proof::RELEASE_DIRECTION then "release"
          end
        end
      end

      def record_refusal(fence:, step:, event_type:, error:, request_id:, reason:, activation_generation: nil,
                         native_effective_on: nil, source_connection_uuid: nil, fence_nonce: nil,
                         payload: {}, in_flight_inventory: {})
        state = fence ? fence.state : "unconfigured"
        safe_generation = if activation_generation.is_a?(Integer) && activation_generation.between?(0, MAX_GENERATION)
          activation_generation
        else
          fence&.activation_generation || 0
        end
        refusal_payload = (payload.is_a?(Hash) ? payload.deep_stringify_keys : {}).merge("step" => step)
        record_event!(
          fence: fence,
          step: step,
          event_type: event_type,
          outcome: "refused",
          refusal_code: error.code,
          from_state: state,
          to_state: state,
          source_connection_uuid: source_connection_uuid || fence&.source_connection_uuid,
          activation_generation: safe_generation,
          native_effective_on: native_effective_on || fence&.native_effective_on,
          fence_nonce: fence_nonce,
          request_id: request_id,
          proof_checksum: nil,
          payload: refusal_payload,
          in_flight_inventory: in_flight_inventory,
          reason: reason
        )
        error
      end

      def record_event!(fence:, step:, event_type:, outcome:, refusal_code:, from_state:, to_state:,
                        source_connection_uuid:, activation_generation:, native_effective_on:,
                        fence_nonce:, request_id:, proof_checksum:, payload:, in_flight_inventory:, reason:)
        event = PayrollPeriodOwnershipFenceEvent.create!(
          fence: fence,
          actor_user: actor,
          event_type: event_type,
          outcome: outcome,
          refusal_code: refusal_code,
          from_state: from_state,
          to_state: to_state,
          source_connection_uuid: source_connection_uuid,
          activation_generation: activation_generation,
          native_effective_on: native_effective_on,
          fence_nonce: fence_nonce,
          request_id: request_id,
          proof_checksum: proof_checksum,
          payload: (payload || {}).merge("request_fingerprint" => @request_fingerprint).compact,
          in_flight_inventory: in_flight_inventory || {},
          reason: reason,
          created_at: now
        )
        AuditLog.record!(
          action: "payroll_period_ownership_fence.#{event_type}",
          actor: actor,
          source: "admin",
          event_category: "payroll",
          outcome: outcome == "applied" ? "succeeded" : "denied",
          auditable: event,
          subject_name: "Period ownership fence#{native_effective_on ? " from #{native_effective_on.iso8601}" : ""}",
          metadata: {
            step: step,
            event_type: event_type,
            outcome: outcome,
            refusal_code: refusal_code,
            from_state: from_state,
            to_state: to_state,
            source_connection_uuid: source_connection_uuid,
            activation_generation: activation_generation,
            native_effective_on: native_effective_on&.iso8601,
            proof_checksum: proof_checksum,
            request_id: request_id,
            reason: reason
          }.compact
        )
        event
      end

      def generation_jump_baseline(fence:, source_connection_uuid:)
        scope_connection_uuid = fence&.fenced? ? fence.source_connection_uuid : source_connection_uuid
        base_scope = PayrollPeriodOwnershipFenceEvent.where(
          event_type: %w[activation_applied activation_refused],
          source_connection_uuid: scope_connection_uuid
        )
        prior_activate_generation = base_scope
          .where(refusal_code: nil)
          .or(base_scope.where.not(refusal_code: EXCLUDED_JUMP_BASELINE_REFUSAL_CODES))
          .maximum(:activation_generation)
          .to_i

        [ fence&.activation_generation || 0, prior_activate_generation ].max
      end

      def validate_request_id!(raw)
        value = raw.to_s.strip.downcase
        return value if value.match?(UUID_FORMAT)

        raise Error.new("invalid_request_id", "request_id must be a valid UUID.")
      end

      def validate_reason!(raw)
        value = raw.to_s.strip
        return value if value.length.between?(1, 500)

        raise Error.new("invalid_reason", "reason must be between 1 and 500 characters.")
      end

      # Only a JSON boolean accounts for in-flight work (an omitted key is `false` at the controller;
      # an explicit null is refused). Rails' boolean cast would
      # turn an unrecognized string such as "disabled" into true and silently confirm accounting.
      def parse_account_flag!(value)
        return value if value == true || value == false

        raise Error.new("invalid_fence_request", "account_for_in_flight must be true or false.")
      end

      # The submitted operation exactly as received (signature included), so a retry
      # that changes any signed or accounting input is a different request. A non-hash value
      # keeps its own type: `false`, `nil` and `{}` are three different submissions.
      def raw_hash(raw)
        value = raw.respond_to?(:to_unsafe_h) ? raw.to_unsafe_h : raw
        value.is_a?(Hash) ? value.deep_stringify_keys : value
      end

      def fingerprint_for(step, **operation)
        CanonicalPayload.checksum({ "step" => step }.merge(operation.deep_stringify_keys))
      end

      def sanitized_hash(raw)
        hash = raw.respond_to?(:to_unsafe_h) ? raw.to_unsafe_h : raw
        return {} unless hash.is_a?(Hash)

        hash.deep_stringify_keys.except("signature")
      end
    end
  end
end
