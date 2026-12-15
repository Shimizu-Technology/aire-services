# frozen_string_literal: true

require_relative "support/payroll_period_ownership_fence_guards"

# Companion AIRE-side storage for the two-sided dated period ownership fence
# (p3.16, #889). Additive only: an installation with no fence row is untouched.
# Reverses cleanly while empty and refuses rollback once any fence or event row
# exists.
class CreatePayrollPeriodOwnershipFences < ActiveRecord::Migration[8.1]
  FENCE_TABLE = :payroll_period_ownership_fences
  EVENT_TABLE = :payroll_period_ownership_fence_events
  STATES = %w[legacy_open fenced].freeze
  EVENT_STATES = %w[unconfigured legacy_open fenced].freeze
  EVENT_TYPES = %w[
    activation_applied activation_refused
    release_applied release_refused
    stale_generation_rejected
  ].freeze

  def up
    execute "SET LOCAL lock_timeout = '5s'"

    create_table FENCE_TABLE do |t|
      t.string :source_key, null: false, default: "aire_services"
      t.string :source_connection_uuid, null: false
      t.string :state, null: false, default: "fenced"
      t.date :native_effective_on, null: false
      t.integer :activation_generation, null: false
      t.string :fence_nonce, null: false
      t.datetime :fenced_at
      t.datetime :accounted_at
      t.string :proof_checksum
      t.jsonb :in_flight_accounting, null: false, default: {}
      t.datetime :released_at
      t.string :release_checksum
      t.bigint :updated_by_user_id, null: false
      t.integer :lock_version, null: false, default: 0
      t.timestamps

      t.index :updated_by_user_id, name: :idx_payroll_pof_updated_by

      t.check_constraint "id = 1", name: :payroll_pof_singleton_check
      t.check_constraint "source_key = 'aire_services'", name: :payroll_pof_source_key_check
      t.check_constraint "source_connection_uuid ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'",
        name: :payroll_pof_connection_uuid_check
      t.check_constraint "state IN (#{STATES.map { |s| "'#{s}'" }.join(', ')})", name: :payroll_pof_state_check
      # EXTRACT returns NULL for infinity, which a CHECK accepts, so finiteness is explicit.
      t.check_constraint "isfinite(native_effective_on) AND EXTRACT(DAY FROM native_effective_on) IN (1, 16)",
        name: :payroll_pof_effective_day_check
      t.check_constraint "activation_generation >= 1", name: :payroll_pof_generation_check
      t.check_constraint "fence_nonce ~ '^[0-9a-f]{32,64}$'", name: :payroll_pof_nonce_check
      t.check_constraint "proof_checksum IS NULL OR proof_checksum ~ '^[0-9a-f]{64}$'", name: :payroll_pof_proof_checksum_check
      t.check_constraint "release_checksum IS NULL OR release_checksum ~ '^[0-9a-f]{64}$'", name: :payroll_pof_release_checksum_check
      t.check_constraint <<~SQL.squish, name: :payroll_pof_fenced_proof_check
        state <> 'fenced' OR (
          fenced_at IS NOT NULL AND accounted_at IS NOT NULL AND proof_checksum IS NOT NULL
        )
      SQL
      t.check_constraint <<~SQL.squish, name: :payroll_pof_released_proof_check
        state <> 'legacy_open' OR (
          released_at IS NOT NULL AND release_checksum IS NOT NULL
        )
      SQL
    end
    add_foreign_key FENCE_TABLE, :users, column: :updated_by_user_id, on_delete: :restrict

    create_table EVENT_TABLE do |t|
      t.bigint :fence_id
      t.bigint :actor_user_id, null: false
      t.string :event_type, null: false
      t.string :outcome, null: false
      t.string :refusal_code
      t.string :from_state, null: false
      t.string :to_state, null: false
      t.string :source_connection_uuid
      t.integer :activation_generation, null: false
      t.date :native_effective_on
      t.string :fence_nonce
      t.string :request_id, null: false
      t.string :proof_checksum
      t.jsonb :payload, null: false, default: {}
      t.jsonb :in_flight_inventory, null: false, default: {}
      t.text :reason, null: false
      t.datetime :created_at, null: false

      t.index :request_id, unique: true, name: :idx_payroll_pofe_request
      t.index %i[fence_id created_at], name: :idx_payroll_pofe_fence_time
      t.index :created_at, name: :idx_payroll_pofe_created_at
      t.index :actor_user_id, name: :idx_payroll_pofe_actor

      t.check_constraint "event_type IN (#{EVENT_TYPES.map { |s| "'#{s}'" }.join(', ')})", name: :payroll_pofe_type_check
      t.check_constraint "outcome IN ('applied', 'refused')", name: :payroll_pofe_outcome_check
      # Every refusal code is a lowercase ASCII snake_case slug. A character class, not a whitespace
      # test, so U+FEFF, U+00A0 and other Unicode blanks are rejected whatever the database locale.
      t.check_constraint "(outcome = 'refused' AND refusal_code IS NOT NULL AND refusal_code ~ '^[a-z][a-z0-9_]*$') OR (outcome = 'applied' AND refusal_code IS NULL)",
        name: :payroll_pofe_refusal_check
      t.check_constraint "from_state IN (#{EVENT_STATES.map { |s| "'#{s}'" }.join(', ')})", name: :payroll_pofe_from_state_check
      t.check_constraint "to_state IN (#{EVENT_STATES.map { |s| "'#{s}'" }.join(', ')})", name: :payroll_pofe_to_state_check
      t.check_constraint "activation_generation >= 0", name: :payroll_pofe_generation_check
      t.check_constraint "char_length(btrim(reason)) BETWEEN 1 AND 500", name: :payroll_pofe_reason_check
      t.check_constraint "request_id ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'",
        name: :payroll_pofe_request_check
      t.check_constraint "proof_checksum IS NULL OR proof_checksum ~ '^[0-9a-f]{64}$'",
        name: :payroll_pofe_checksum_check
    end
    add_foreign_key EVENT_TABLE, FENCE_TABLE, column: :fence_id, on_delete: :restrict
    add_foreign_key EVENT_TABLE, :users, column: :actor_user_id, on_delete: :restrict

    execute PayrollPeriodOwnershipFenceGuards.schema_sql
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    PayrollPeriodOwnershipFenceGuards.refuse_retained_evidence!(connection)

    drop_table EVENT_TABLE if table_exists?(EVENT_TABLE)
    drop_table FENCE_TABLE if table_exists?(FENCE_TABLE)
    execute "DROP FUNCTION IF EXISTS protect_payroll_period_ownership_fence_events()"
    execute "DROP FUNCTION IF EXISTS protect_payroll_period_ownership_fences()"
  end
end
