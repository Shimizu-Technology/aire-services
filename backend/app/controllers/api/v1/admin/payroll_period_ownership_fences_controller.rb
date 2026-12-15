# frozen_string_literal: true

module Api
  module V1
    module Admin
      # Companion AIRE-side handshake endpoints for the two-sided dated period
      # ownership fence (p3.16, #889).
      #
      # Access: owners and admins only (:manage_payroll). Managers and employees
      # receive 403 before the dark gate is checked, so unauthorized callers
      # never observe feature-flag or fence state.
      # Dark gate: returns 404 unless PAYROLL_PERIOD_OWNERSHIP_FENCE_ENABLED=true.
      # Caching: every response, including errors, carries Cache-Control: private, no-store.
      class PayrollPeriodOwnershipFencesController < BaseController
        prepend_before_action { response.headers["Cache-Control"] = "private, no-store" }

        rescue_from ::Payroll::PeriodOwnershipFence::Error, with: :render_fence_error

        before_action -> { require_capability!(:manage_payroll) }
        before_action :require_fence_enabled!

        def show
          Current.domain_audit_recorded = true
          render json: ::Payroll::PeriodOwnershipFence::Presenter.show
        end

        def inventory
          Current.domain_audit_recorded = true
          render json: ::Payroll::PeriodOwnershipFence::Presenter.inventory(
            native_effective_on: params[:native_effective_on],
            precreated_drafts: precreated_drafts_param
          )
        end

        def activate
          Current.domain_audit_recorded = true
          input = request_body
          fence_request = input["external_fence_request"]
          if fence_request.nil? && input.key?("contract_version")
            fence_request = input.slice(
              "contract_version", "direction", "source_key", "source_connection_uuid",
              "native_effective_on", "activation_generation", "fence_nonce",
              "required_in_flight_categories", "external_proof_required"
            )
          end

          result = transitions.activate(
            request_id: input["request_id"],
            reason: input["reason"],
            external_fence_request: fence_request,
            account_for_in_flight: input.key?("account_for_in_flight") ? input["account_for_in_flight"] : false,
            precreated_drafts: input["precreated_drafts"]
          )
          respond_with_result(result, created: true)
        end

        def release
          Current.domain_audit_recorded = true
          input = request_body
          result = transitions.release(
            request_id: input["request_id"],
            reason: input["reason"],
            external_release: input["external_release"]
          )
          respond_with_result(result, created: false)
        end

        private

        def request_body
          request.request_parameters
        end

        # Same range as activation: a digits-only query string within 0..MAX_GENERATION.
        def precreated_drafts_param
          raw = params[:precreated_drafts]
          return 0 if raw.blank?

          text = raw.to_s
          value = text.match?(/\A\d+\z/) ? text.to_i : text
          ::Payroll::PeriodOwnershipFence.validate_draft_count!(value)
        end

        def transitions
          ::Payroll::PeriodOwnershipFence::Transitions.new(actor: current_user)
        end

        def respond_with_result(result, created:)
          response.headers["X-Idempotent-Replay"] = "true" if result.replayed
          # `fence`, `event` and `external_fence_verification` come from this
          # transition's own result so a concurrent release cannot pair a newer
          # fence with this event or proof. `inventory` and `recent_events` are
          # live reads taken after the transition.
          payload = ::Payroll::PeriodOwnershipFence::Presenter.show(fence: result.fence)
          payload[:event] = ::Payroll::PeriodOwnershipFence::Presenter.serialize_event(result.event) if result.event
          payload[:external_fence_verification] = result.verification if result.verification
          render json: payload, status: created && !result.replayed ? :created : :ok
        end

        def require_fence_enabled!
          return if ::Payroll::PeriodOwnershipFence.enabled?

          Current.domain_audit_recorded = true
          render json: { code: "period_ownership_fence_disabled", error: "Period ownership fence is not enabled." },
                 status: :not_found
        end

        def render_fence_error(error)
          Current.domain_audit_recorded = true
          render json: { code: error.code, error: error.message }.merge(error.details), status: error.status
        end
      end
    end
  end
end
