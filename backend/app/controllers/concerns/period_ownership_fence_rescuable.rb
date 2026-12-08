# frozen_string_literal: true

module PeriodOwnershipFenceRescuable
  extend ActiveSupport::Concern

  included do
    rescue_from ::Payroll::PeriodOwnershipFence::PeriodOwnedByNative, with: :render_period_ownership_fence_refusal
  end

  private

  def render_period_ownership_fence_refusal(error)
    render json: { error: error.message, code: error.code }.merge(error.details), status: error.status
  end
end
