# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261208100000_create_payroll_period_ownership_fences")

RSpec.describe CreatePayrollPeriodOwnershipFences do
  let(:connection) { ActiveRecord::Base.connection }
  let(:admin) { create(:user, :admin) }
  let(:connection_uuid) { SecureRandom.uuid }
  let(:nonce) { SecureRandom.hex(16) }
  let(:checksum) { Digest::SHA256.hexdigest("proof") }
  let(:release_checksum) { Digest::SHA256.hexdigest("release") }

  def run_migration(direction)
    migration = described_class.new
    migration.suppress_messages { migration.migrate(direction) }
  end

  def create_fence!(overrides = {})
    PayrollPeriodOwnershipFence.create!({
      id: 1,
      source_key: "aire_services",
      source_connection_uuid: connection_uuid,
      state: "fenced",
      native_effective_on: Date.new(2026, 12, 16),
      activation_generation: 1,
      fence_nonce: nonce,
      fenced_at: Time.current,
      accounted_at: Time.current,
      proof_checksum: checksum,
      in_flight_accounting: {},
      updated_by_user: admin
    }.merge(overrides))
  end

  describe "reversibility and evidence retention", :truncation do
    around do |example|
      self.use_transactional_tests = false
      PayrollPeriodOwnershipFenceGuards.tables_cleanup = false if PayrollPeriodOwnershipFenceGuards.respond_to?(:tables_cleanup=)
      example.run
    ensure
      unless connection.table_exists?(:payroll_period_ownership_fences) &&
             connection.table_exists?(:payroll_period_ownership_fence_events)
        run_migration(:up)
      end
      # Reset test state cleanly by recreating empty tables only if empty; if tests inserted rows,
      # remove them via trigger bypass inside test teardown only.
      if connection.select_value("SELECT EXISTS (SELECT 1 FROM payroll_period_ownership_fence_events)") ||
         connection.select_value("SELECT EXISTS (SELECT 1 FROM payroll_period_ownership_fences)")
        connection.execute("DROP TRIGGER IF EXISTS payroll_period_ownership_fence_events_append_only ON payroll_period_ownership_fence_events")
        connection.execute("DROP TRIGGER IF EXISTS payroll_period_ownership_fences_lifecycle ON payroll_period_ownership_fences")
        connection.execute("DELETE FROM payroll_period_ownership_fence_events")
        connection.execute("DELETE FROM payroll_period_ownership_fences")
        connection.execute(PayrollPeriodOwnershipFenceGuards.schema_sql)
      end
      User.where(id: admin.id).delete_all if defined?(@created_admin_id)
      self.use_transactional_tests = true
    end

    it "reverses cleanly while both tables are empty and migrates back up" do
      expect(PayrollPeriodOwnershipFence.count).to eq(0)
      expect(PayrollPeriodOwnershipFenceEvent.count).to eq(0)

      run_migration(:down)
      expect(connection.table_exists?(:payroll_period_ownership_fences)).to be(false)
      expect(connection.table_exists?(:payroll_period_ownership_fence_events)).to be(false)

      run_migration(:up)
      expect(connection.table_exists?(:payroll_period_ownership_fences)).to be(true)
      expect(connection.table_exists?(:payroll_period_ownership_fence_events)).to be(true)
    end

    it "refuses to roll back when a fence row exists" do
      @created_admin_id = admin.id
      create_fence!

      expect { run_migration(:down) }.to raise_error(ActiveRecord::IrreversibleMigration, /must be retained/)
      expect(connection.table_exists?(:payroll_period_ownership_fences)).to be(true)
      expect(connection.table_exists?(:payroll_period_ownership_fence_events)).to be(true)
    end

    it "refuses to roll back when only an event row exists" do
      @created_admin_id = admin.id
      PayrollPeriodOwnershipFenceEvent.create!(
        fence: nil,
        actor_user: admin,
        event_type: "activation_refused",
        outcome: "refused",
        refusal_code: "invalid_effective_date",
        from_state: "unconfigured",
        to_state: "unconfigured",
        activation_generation: 0,
        request_id: SecureRandom.uuid,
        reason: "Refusal evidence",
        created_at: Time.current
      )

      expect { run_migration(:down) }.to raise_error(ActiveRecord::IrreversibleMigration, /must be retained/)
      expect(connection.table_exists?(:payroll_period_ownership_fence_events)).to be(true)
    end
  end

  describe "database constraints and triggers" do
    it "enforces singleton id = 1 and semimonthly boundary day" do
      admin_id = admin.id

      expect do
        connection.transaction(requires_new: true) do
          connection.execute(<<~SQL)
            INSERT INTO payroll_period_ownership_fences
              (id, source_key, source_connection_uuid, state, native_effective_on, activation_generation, fence_nonce, fenced_at, accounted_at, proof_checksum, updated_by_user_id, created_at, updated_at)
            VALUES
              (2, 'aire_services', '#{connection_uuid}', 'fenced', '2026-12-16', 1, '#{nonce}', NOW(), NOW(), '#{checksum}', #{admin_id}, NOW(), NOW())
          SQL
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /payroll_pof_singleton_check/)

      expect do
        connection.transaction(requires_new: true) do
          connection.execute(<<~SQL)
            INSERT INTO payroll_period_ownership_fences
              (id, source_key, source_connection_uuid, state, native_effective_on, activation_generation, fence_nonce, fenced_at, accounted_at, proof_checksum, updated_by_user_id, created_at, updated_at)
            VALUES
              (1, 'aire_services', '#{connection_uuid}', 'fenced', '2026-12-10', 1, '#{nonce}', NOW(), NOW(), '#{checksum}', #{admin_id}, NOW(), NOW())
          SQL
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /payroll_pof_effective_day_check/)
    end

    it "enforces strictly monotonic generation, immutable effective date while fenced, and no DELETE/TRUNCATE" do
      fence = create_fence!

      # Same or lower generation rejected by trigger
      expect do
        connection.transaction(requires_new: true) do
          connection.execute("UPDATE payroll_period_ownership_fences SET activation_generation = 1 WHERE id = 1")
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /strictly increase/)

      # Effective date change while fenced rejected by trigger
      expect do
        connection.transaction(requires_new: true) do
          connection.execute("UPDATE payroll_period_ownership_fences SET activation_generation = 2, native_effective_on = '2027-01-01' WHERE id = 1")
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /immutable while the fence is active/)

      # DELETE and TRUNCATE rejected by triggers
      [ "DELETE FROM payroll_period_ownership_fences", "TRUNCATE payroll_period_ownership_fences CASCADE" ].each do |sql|
        expect do
          connection.transaction(requires_new: true) { connection.execute(sql) }
        end.to raise_error(ActiveRecord::StatementInvalid, /cannot be deleted|append-only evidence/)
      end

      # Valid transition fenced -> legacy_open requires released_at & release_checksum
      expect do
        connection.transaction(requires_new: true) do
          connection.execute("UPDATE payroll_period_ownership_fences SET state = 'legacy_open', activation_generation = 2 WHERE id = 1")
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /payroll_pof_released_proof_check/)

      fence.update!(state: "legacy_open", activation_generation: 2, released_at: Time.current, release_checksum: release_checksum)
      # Once legacy_open, effective date MAY change on next activation
      fence.update!(
        state: "fenced",
        activation_generation: 3,
        native_effective_on: Date.new(2027, 1, 1),
        fenced_at: Time.current,
        accounted_at: Time.current,
        proof_checksum: checksum
      )
      expect(fence.reload.native_effective_on).to eq(Date.new(2027, 1, 1))
    end

    it "enforces append-only events (no UPDATE, DELETE, or TRUNCATE)" do
      fence = create_fence!
      event = PayrollPeriodOwnershipFenceEvent.create!(
        fence: fence,
        actor_user: admin,
        event_type: "activation_applied",
        outcome: "applied",
        from_state: "unconfigured",
        to_state: "fenced",
        activation_generation: 1,
        native_effective_on: Date.new(2026, 12, 16),
        request_id: SecureRandom.uuid,
        proof_checksum: checksum,
        reason: "Initial fence",
        created_at: Time.current
      )

      [
        "UPDATE payroll_period_ownership_fence_events SET reason = 'tampered' WHERE id = #{event.id}",
        "DELETE FROM payroll_period_ownership_fence_events WHERE id = #{event.id}",
        "TRUNCATE payroll_period_ownership_fence_events"
      ].each do |sql|
        expect do
          connection.transaction(requires_new: true) { connection.execute(sql) }
        end.to raise_error(ActiveRecord::StatementInvalid, /append-only evidence/)
      end
    end
  end
end
