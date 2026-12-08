# frozen_string_literal: true

# Singleton (id = 1) installation-level dated period ownership fence (p3.16, #889).
# While `state == "fenced"`, AIRE refuses every write touching work_date >= native_effective_on
# or any pay period overlapping/starting on or after native_effective_on, while leaving
# pre-boundary legacy periods completely open.
class PayrollPeriodOwnershipFence < ApplicationRecord
  SINGLETON_ID = 1
  SOURCE_KEY = "aire_services"
  STATES = %w[legacy_open fenced].freeze
  SEMIMONTHLY_DAYS = [ 1, 16 ].freeze
  UUID_FORMAT = /\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/
  NONCE_FORMAT = /\A[0-9a-f]{32,64}\z/
  CHECKSUM_FORMAT = /\A[0-9a-f]{64}\z/

  belongs_to :updated_by_user, class_name: "User"
  has_many :events,
           class_name: "PayrollPeriodOwnershipFenceEvent",
           foreign_key: :fence_id,
           dependent: :restrict_with_error,
           inverse_of: :fence

  validates :source_key, inclusion: { in: [ SOURCE_KEY ] }
  validates :source_connection_uuid, presence: true, format: { with: UUID_FORMAT }
  validates :state, presence: true, inclusion: { in: STATES }
  validates :native_effective_on, presence: true
  validates :activation_generation,
            numericality: { only_integer: true, greater_than_or_equal_to: 1, less_than_or_equal_to: Payroll::PeriodOwnershipFence::MAX_GENERATION }
  validates :fence_nonce, presence: true, format: { with: NONCE_FORMAT }
  validates :proof_checksum, format: { with: CHECKSUM_FORMAT }, allow_nil: true
  validates :release_checksum, format: { with: CHECKSUM_FORMAT }, allow_nil: true
  validate :semimonthly_effective_date
  validate :proof_fields_present_for_state

  def fenced?
    state == "fenced"
  end

  def legacy_open?
    state == "legacy_open"
  end

  def enforcing?
    fenced?
  end

  private

  def semimonthly_effective_date
    return if native_effective_on.nil? || SEMIMONTHLY_DAYS.include?(native_effective_on.day)

    errors.add(:native_effective_on, "must be the 1st or 16th of a month")
  end

  def proof_fields_present_for_state
    if fenced? && (fenced_at.nil? || accounted_at.nil? || proof_checksum.blank?)
      errors.add(:state, "fenced requires fenced_at, accounted_at, and proof_checksum")
    elsif legacy_open? && (released_at.nil? || release_checksum.blank?)
      errors.add(:state, "legacy_open requires released_at and release_checksum")
    end
  end
end
