# frozen_string_literal: true

# Append-only evidence and idempotency log for every dated period ownership fence
# activation, proof emission, refusal, stale retry, and verified release (p3.16, #889).
class PayrollPeriodOwnershipFenceEvent < ApplicationRecord
  EVENT_TYPES = %w[
    activation_applied
    activation_refused
    release_applied
    release_refused
    stale_generation_rejected
  ].freeze
  OUTCOMES = %w[applied refused].freeze
  STATES = %w[unconfigured legacy_open fenced].freeze
  UUID_FORMAT = /\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/
  CHECKSUM_FORMAT = /\A[0-9a-f]{64}\z/
  REFUSAL_CODE_FORMAT = /\A[a-z][a-z0-9_]*\z/

  belongs_to :fence, class_name: "PayrollPeriodOwnershipFence", optional: true, inverse_of: :events
  belongs_to :actor_user, class_name: "User"

  validates :event_type, presence: true, inclusion: { in: EVENT_TYPES }
  validates :outcome, presence: true, inclusion: { in: OUTCOMES }
  validates :from_state, presence: true, inclusion: { in: STATES }
  validates :to_state, presence: true, inclusion: { in: STATES }
  validates :activation_generation,
            numericality: { only_integer: true, greater_than_or_equal_to: 0, less_than_or_equal_to: Payroll::PeriodOwnershipFence::MAX_GENERATION }
  validates :request_id, presence: true, uniqueness: true, format: { with: UUID_FORMAT }
  validates :proof_checksum, format: { with: CHECKSUM_FORMAT }, allow_nil: true
  validates :reason, presence: true
  validate :reason_length_within_bounds
  validate :refusal_code_matches_outcome
  validates :refusal_code, format: { with: REFUSAL_CODE_FORMAT }, allow_nil: true

  scope :recent, -> { order(created_at: :desc, id: :desc) }

  def readonly?
    persisted?
  end

  private

  def reason_length_within_bounds
    length = reason.to_s.strip.length
    return if length.between?(1, 500)

    errors.add(:reason, "must be between 1 and 500 characters")
  end

  def refusal_code_matches_outcome
    if outcome == "refused" && refusal_code.blank?
      errors.add(:refusal_code, "is required when outcome is refused")
    elsif outcome == "applied" && refusal_code.present?
      errors.add(:refusal_code, "must be blank when outcome is applied")
    end
  end
end
