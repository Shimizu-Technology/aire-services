# frozen_string_literal: true

require "openssl"

module Payroll
  module PeriodOwnershipFence
    # Contract v1 cryptographic proof builder (AIRE -> Payroll) and release
    # verifier (Payroll -> AIRE).
    #
    # Byte-for-byte parity with Cornerstone Payroll's
    # Timekeeping::PeriodOwnershipFence::ExternalProof:
    # - checksum  = lowercase hex SHA-256 of compact JSON with recursively sorted keys,
    #               excluding "checksum" and "signature".
    # - signature = lowercase hex HMAC-SHA256(key = shared_secret, message = UTF-8 bytes
    #               of the 64-character lowercase hex checksum string).
    module Proof
      ACTIVATE_DIRECTION = "activate_native"
      RELEASE_DIRECTION = "release_external"
      IN_FLIGHT_CATEGORIES = %w[
        open_shifts
        pending_finalizers
        in_flight_batches
        in_flight_imports
        undelivered_calendar_publications
        precreated_drafts
      ].freeze
      NATIVE_IN_FLIGHT_CATEGORIES = %w[
        open_shifts
        unclosed_native_periods
        uncovered_native_shifts
      ].freeze
      CHECKSUM_FORMAT = /\A[0-9a-f]{64}\z/
      NONCE_FORMAT = /\A[0-9a-f]{32,64}\z/
      MAX_CLOCK_SKEW = 5.minutes

      module_function

      def checksum(payload)
        CanonicalPayload.checksum(payload.deep_stringify_keys.except("checksum", "signature"))
      end

      def sign(checksum_hex, env: ENV)
        secret = resolve_shared_secret!(env: env)
        OpenSSL::HMAC.hexdigest("SHA256", secret, checksum_hex)
      end

      def resolve_shared_secret!(env: ENV)
        if StagingOutboundPolicy.staging?(env)
          begin
            StagingOutboundPolicy.validate_shared_secret!(env: env)
          rescue StagingOutboundPolicy::ConfigurationError
            raise Error.new(
              "external_proof_unverifiable",
              "The payroll shared secret is not validly configured for staging, so fence proofs cannot be signed or verified."
            )
          end
          secret = env["PAYROLL_SHARED_SECRET"].to_s
        else
          secret = env["PAYROLL_SHARED_SECRET"].presence || env["TIME_TRACKING_EXPORT_SECRET"].presence
        end

        return secret if secret.present?

        raise Error.new(
          "external_proof_unverifiable",
          "No payroll shared secret is configured, so fence proofs cannot be signed or verified."
        )
      end

      # Builds the exact signed `external_fence_verification` JSON object that
      # Cornerstone Payroll's `complete_activation` verifies.
      def build_activation_verification(fence:, env: ENV)
        in_flight = IN_FLIGHT_CATEGORIES.each_with_object({}) do |category, result|
          entry = fence.in_flight_accounting.is_a?(Hash) ? fence.in_flight_accounting[category] : nil
          observed = entry.is_a?(Hash) ? entry["observed"].to_i : 0
          accounted = entry.is_a?(Hash) ? entry["accounted"].to_i : 0
          result[category] = { "observed" => observed, "accounted" => accounted }
        end

        payload = {
          "contract_version" => CONTRACT_VERSION,
          "direction" => ACTIVATE_DIRECTION,
          "source_key" => fence.source_key,
          "source_connection_uuid" => fence.source_connection_uuid,
          "native_effective_on" => fence.native_effective_on.iso8601,
          "activation_generation" => fence.activation_generation,
          "fence_nonce" => fence.fence_nonce,
          "external_writes_fenced" => true,
          "fenced_from_work_date" => fence.native_effective_on.iso8601,
          "fenced_at" => fence.fenced_at.utc.iso8601,
          "accounted_at" => fence.accounted_at.utc.iso8601,
          "in_flight" => in_flight
        }

        computed_checksum = checksum(payload)
        payload["checksum"] = computed_checksum
        payload["signature"] = sign(computed_checksum, env: env)
        payload
      end

      # Verifies Payroll's signed `external_release` JSON object before AIRE
      # reopens writes for dates >= native_effective_on.
      # Returns { release:, checksum:, fence_nonce:, activation_generation:, native_fenced_at:, released_at: }
      # or raises PeriodOwnershipFence::Error.
      def verify_release!(raw, fence:, now: Time.current, env: ENV)
        release = normalize_hash!(raw, code: "external_release_invalid", message: "Send Cornerstone Payroll's signed external_release payload.")
        validate_release_shape!(release)
        validate_release_generation!(release, fence)
        validate_release_binding!(release, fence)
        native_fenced_at = parse_time!(release["native_fenced_at"], "native_fenced_at", now)
        released_at = parse_time!(release["released_at"], "released_at", now)
        validate_release_order!(native_fenced_at, released_at)
        validate_native_fenced!(release)
        validate_native_in_flight!(release)
        verify_release_integrity!(release, env: env)

        {
          release: release.except("signature"),
          checksum: release.fetch("checksum"),
          fence_nonce: release.fetch("fence_nonce"),
          activation_generation: release.fetch("activation_generation"),
          native_fenced_at: native_fenced_at,
          released_at: released_at
        }
      end

      def normalize_hash!(raw, code:, message:)
        hash = raw.respond_to?(:to_unsafe_h) ? raw.to_unsafe_h : raw
        raise Error.new(code, message) unless hash.is_a?(Hash)

        hash.deep_stringify_keys
      end

      def validate_release_shape!(release)
        unless release["contract_version"] == CONTRACT_VERSION && release["direction"] == RELEASE_DIRECTION
          raise Error.new(
            "external_release_invalid",
            "The external release is not a version #{CONTRACT_VERSION} release_external payload."
          )
        end
        unless release["fence_nonce"].to_s.match?(NONCE_FORMAT)
          raise Error.new("external_release_invalid", "The external release needs a valid fence_nonce.")
        end
        unless release["checksum"].to_s.match?(CHECKSUM_FORMAT)
          raise Error.new("external_release_invalid", "The external release needs a SHA-256 checksum.")
        end
      end

      def validate_release_generation!(release, fence)
        generation = release["activation_generation"]
        unless generation.is_a?(Integer) && generation.between?(1, MAX_GENERATION)
          raise Error.new(
            "external_release_invalid",
            "The external release needs an integer activation_generation between 1 and #{MAX_GENERATION}."
          )
        end
        return if generation > fence.activation_generation

        raise Error.new(
          "stale_fence_generation",
          "This release belongs to an earlier or already-applied generation and cannot reopen AIRE writes.",
          status: :conflict,
          details: { current_generation: fence.activation_generation, release_generation: generation }
        )
      end

      def validate_release_binding!(release, fence)
        mismatched = []
        mismatched << "source_key" unless release["source_key"] == fence.source_key
        mismatched << "source_connection_uuid" unless secure_equal?(release["source_connection_uuid"], fence.source_connection_uuid)
        mismatched << "native_effective_on" unless release["native_effective_on"] == fence.native_effective_on.iso8601
        return if mismatched.empty?

        raise Error.new(
          "external_release_mismatch",
          "The external release does not match AIRE's active period ownership fence.",
          details: { mismatched: mismatched }
        )
      end

      # The signature binds both timestamps but not their order; a release cannot
      # take effect before Payroll reports its native writer was fenced.
      def validate_release_order!(native_fenced_at, released_at)
        return if released_at >= native_fenced_at

        raise Error.new(
          "external_release_invalid",
          "The external release's released_at cannot precede its native_fenced_at."
        )
      end

      def validate_native_fenced!(release)
        return if release["native_writer_fenced"] == true

        raise Error.new(
          "native_writer_not_fenced",
          "Cornerstone Payroll has not confirmed that its native timekeeping writer is fenced."
        )
      end

      def validate_native_in_flight!(release)
        in_flight = release["native_in_flight"]
        unaccounted = NATIVE_IN_FLIGHT_CATEGORIES.select do |category|
          !(in_flight.is_a?(Hash) && in_flight[category].is_a?(Integer) && in_flight[category].zero?)
        end
        return if unaccounted.empty?

        raise Error.new(
          "native_in_flight_unaccounted",
          "Cornerstone Payroll still has unhandled native timekeeping writes and cannot release AIRE yet.",
          details: { unaccounted_categories: unaccounted }
        )
      end

      def verify_release_integrity!(release, env: ENV)
        expected_checksum = checksum(release)
        unless secure_equal?(release["checksum"], expected_checksum)
          raise Error.new("external_release_checksum_invalid", "The external release checksum does not match its contents.")
        end

        expected_signature = sign(release["checksum"], env: env)
        return if secure_equal?(release["signature"], expected_signature)

        raise Error.new("external_release_signature_invalid", "The external release signature is missing or invalid.")
      end

      def parse_time!(value, name, now)
        time = Time.iso8601(value.to_s)
        raise ArgumentError if time > now + MAX_CLOCK_SKEW

        time
      rescue ArgumentError
        raise Error.new("external_release_invalid", "The external release needs a valid #{name} timestamp that is not in the future.")
      end

      def secure_equal?(left, right)
        left = left.to_s
        right = right.to_s
        left.present? && left.bytesize == right.bytesize && ActiveSupport::SecurityUtils.secure_compare(left, right)
      end
    end
  end
end
