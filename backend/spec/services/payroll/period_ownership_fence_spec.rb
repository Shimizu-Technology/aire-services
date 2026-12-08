# frozen_string_literal: true

require "rails_helper"
require "openssl"

RSpec.describe Payroll::PeriodOwnershipFence do
  let(:admin) { create(:user, :admin) }
  let(:employee) { create(:user, :employee) }
  let(:category) { create(:time_category) }
  let(:shared_secret) { "test-period-ownership-fence-shared-secret-32bytes" }
  let(:env) { { "PAYROLL_SHARED_SECRET" => shared_secret, "PAYROLL_PERIOD_OWNERSHIP_FENCE_ENABLED" => "true" } }
  let(:connection_uuid) { SecureRandom.uuid }
  let(:nonce) { SecureRandom.hex(16) }
  let(:guam) { ActiveSupport::TimeZone["Pacific/Guam"] }
  let(:now) { guam.local(2026, 12, 10, 9, 0, 0) }
  let(:effective_on) { Date.new(2026, 12, 16) }

  def fence_request(overrides = {})
    {
      "contract_version" => 1,
      "direction" => "activate_native",
      "source_key" => "aire_services",
      "source_connection_uuid" => connection_uuid,
      "native_effective_on" => effective_on.iso8601,
      "activation_generation" => 1,
      "fence_nonce" => nonce,
      "required_in_flight_categories" => Payroll::PeriodOwnershipFence::Proof::IN_FLIGHT_CATEGORIES,
      "external_proof_required" => true
    }.merge(overrides)
  end

  def signed_release(overrides = {}, secret: shared_secret)
    payload = {
      "contract_version" => 1,
      "direction" => "release_external",
      "source_key" => "aire_services",
      "source_connection_uuid" => connection_uuid,
      "native_effective_on" => effective_on.iso8601,
      "activation_generation" => 2,
      "fence_nonce" => SecureRandom.hex(16),
      "native_writer_fenced" => true,
      "native_fenced_at" => (now + 1.hour).utc.iso8601,
      "native_in_flight" => {
        "open_shifts" => 0,
        "unclosed_native_periods" => 0,
        "uncovered_native_shifts" => 0
      },
      "released_at" => (now + 1.hour + 5.minutes).utc.iso8601
    }.merge(overrides)
    checksum = Payroll::CanonicalPayload.checksum(payload.except("checksum", "signature"))
    payload["checksum"] = overrides.fetch("checksum", checksum)
    if secret && !overrides.key?("signature")
      payload["signature"] = OpenSSL::HMAC.hexdigest("SHA256", secret, payload["checksum"])
    elsif overrides.key?("signature")
      payload["signature"] = overrides["signature"]
    end
    payload
  end

  def transitions(at: now, custom_env: env)
    Payroll::PeriodOwnershipFence::Transitions.new(actor: admin, now: at, env: custom_env)
  end

  describe "dark-gate feature flag" do
    it "defaults to disabled unless PAYROLL_PERIOD_OWNERSHIP_FENCE_ENABLED=true" do
      expect(described_class.enabled?(env: {})).to be(false)
      expect(described_class.enabled?(env: { "PAYROLL_PERIOD_OWNERSHIP_FENCE_ENABLED" => "false" })).to be(false)
      expect(described_class.enabled?(env: { "PAYROLL_PERIOD_OWNERSHIP_FENCE_ENABLED" => "true" })).to be(true)
    end

    it "keeps enforcing an existing fence row even when the feature flag is later toggled off" do
      transitions.activate(
        request_id: SecureRandom.uuid,
        reason: "Cut over to native timekeeping",
        external_fence_request: fence_request
      )

      expect(described_class.enabled?(env: { "PAYROLL_PERIOD_OWNERSHIP_FENCE_ENABLED" => "false" })).to be(false)
      expect(described_class.work_date_fenced?(work_date: effective_on, lock: nil)).to be(true)
      expect { described_class.require_work_date_writable!(work_date: effective_on, lock: nil) }
        .to raise_error(Payroll::PeriodOwnershipFence::PeriodOwnedByNative)
      expect(described_class.work_date_fenced?(work_date: effective_on - 1.day, lock: nil)).to be(false)
    end
  end

  describe "Contract v1 proof generation and byte-for-byte Payroll parity" do
    it "produces exact canonical SHA-256 checksum and HMAC-SHA256 signature over hex checksum string" do
      result = transitions.activate(
        request_id: SecureRandom.uuid,
        reason: "Activate native timekeeping on Dec 16",
        external_fence_request: fence_request,
        precreated_drafts: 2
      )

      proof = result.verification
      expect(proof["contract_version"]).to eq(1)
      expect(proof["direction"]).to eq("activate_native")
      expect(proof["source_key"]).to eq("aire_services")
      expect(proof["source_connection_uuid"]).to eq(connection_uuid)
      expect(proof["native_effective_on"]).to eq("2026-12-16")
      expect(proof["activation_generation"]).to eq(1)
      expect(proof["fence_nonce"]).to eq(nonce)
      expect(proof["external_writes_fenced"]).to be(true)
      expect(proof["fenced_from_work_date"]).to eq("2026-12-16")
      expect(proof["fenced_at"]).to eq(now.utc.iso8601)
      expect(proof["accounted_at"]).to eq(now.utc.iso8601)
      expect(proof["in_flight"]).to eq(
        "open_shifts" => { "observed" => 0, "accounted" => 0 },
        "pending_finalizers" => { "observed" => 0, "accounted" => 0 },
        "in_flight_batches" => { "observed" => 0, "accounted" => 0 },
        "in_flight_imports" => { "observed" => 0, "accounted" => 0 },
        "undelivered_calendar_publications" => { "observed" => 0, "accounted" => 0 },
        "precreated_drafts" => { "observed" => 2, "accounted" => 2 }
      )
      proof["in_flight"].each_value do |entry|
        expect(entry["observed"]).to be_a(Integer)
        expect(entry["accounted"]).to be_a(Integer)
      end

      # Independent Payroll-side verification algorithm (compact sorted-key JSON -> SHA256 hex -> HMAC-SHA256 of hex string)
      unsigned = proof.except("checksum", "signature")
      canonical = Payroll::CanonicalPayload.canonicalize(unsigned)
      compact_json = JSON.generate(canonical)
      expect(compact_json).not_to include(": ")
      expected_checksum = Digest::SHA256.hexdigest(compact_json)
      expected_signature = OpenSSL::HMAC.hexdigest("SHA256", shared_secret, expected_checksum)

      expect(proof["checksum"]).to eq(expected_checksum)
      expect(proof["signature"]).to eq(expected_signature)
      expect(proof["checksum"]).to match(/\A[0-9a-f]{64}\z/)
      expect(proof["signature"]).to match(/\A[0-9a-f]{64}\z/)

      # Stored event payload omits signature
      expect(result.event.payload).not_to have_key("signature")
      expect(result.event.proof_checksum).to eq(expected_checksum)
    end

    it "refuses activation with 422 external_proof_unverifiable when shared secret is unconfigured" do
      expect do
        transitions(custom_env: {}).activate(
          request_id: SecureRandom.uuid,
          reason: "Missing secret check",
          external_fence_request: fence_request
        )
      end.to raise_error(Payroll::PeriodOwnershipFence::Error) do |error|
        expect(error.code).to eq("external_proof_unverifiable")
        expect(error.status).to eq(:unprocessable_entity)
      end

      expect(PayrollPeriodOwnershipFence.count).to eq(0)
      event = PayrollPeriodOwnershipFenceEvent.last
      expect(event.event_type).to eq("activation_refused")
      expect(event.refusal_code).to eq("external_proof_unverifiable")
    end
  end

  describe "in-flight accounting across all 6 categories" do
    before do
      PayrollLockRollout.configure!(starts_on: "2026-10-16", actor: "spec", reason: "Configured for ownership fence spec")
    end

    it "refuses activation when open_shifts exist on or after native_effective_on (while ignoring pre-boundary open shifts)" do
      # Pre-boundary open shift: allowed!
      create(:time_entry, user: employee, time_category: category, work_date: effective_on - 1.day,
             start_time: guam.local(2026, 12, 15, 22), clock_in_at: guam.local(2026, 12, 15, 22),
             end_time: nil, hours: 0, status: "clocked_in", entry_method: "clock")

      # Post-boundary open shift: blocks!
      other_employee = create(:user, :employee)
      create(:time_entry, user: other_employee, time_category: category, work_date: effective_on,
             start_time: guam.local(2026, 12, 16, 8), clock_in_at: guam.local(2026, 12, 16, 8),
             end_time: nil, hours: 0, status: "clocked_in", entry_method: "clock")

      expect do
        transitions.activate(
          request_id: SecureRandom.uuid,
          reason: "Attempt with open post-boundary shift",
          external_fence_request: fence_request,
          account_for_in_flight: true
        )
      end.to raise_error(Payroll::PeriodOwnershipFence::Error) do |error|
        expect(error.code).to eq("external_in_flight_unaccounted")
        expect(error.status).to eq(:conflict)
        expect(error.details[:unaccounted_categories]).to eq([ "open_shifts" ])
        expect(error.details.dig(:in_flight, "open_shifts")).to eq("observed" => 1, "accounted" => 0)
      end
    end

    it "refuses activation when uncommitted in_flight_batches exist on or after native_effective_on" do
      create(:payroll_batch, start_date: Date.new(2026, 12, 16), end_date: Date.new(2026, 12, 31))

      expect do
        transitions.activate(
          request_id: SecureRandom.uuid,
          reason: "Attempt with uncommitted post-boundary batch",
          external_fence_request: fence_request,
          account_for_in_flight: true
        )
      end.to raise_error(Payroll::PeriodOwnershipFence::Error) do |error|
        expect(error.code).to eq("external_in_flight_unaccounted")
        expect(error.details[:unaccounted_categories]).to eq([ "in_flight_batches" ])
      end
    end

    it "accounts for pending_finalizers and in_flight_imports (invalidating active summary exports) when account_for_in_flight is true" do
      Payroll::CalendarPeriodPublisher.new({
        schema_version: "2.0",
        external_pay_period_id: "dec-b",
        start_date: "2026-12-16",
        end_date: "2026-12-31",
        pay_date: "2027-01-15",
        previous_regular_pay_date: "2026-12-31",
        cutoff_at: "2027-01-07T17:00:00+10:00",
        cutoff_rule: "after_previous_regular_payday",
        cutoff_days: 7,
        schedule_version: 1,
        publication_id: SecureRandom.uuid,
        lock_mode: "scheduled",
        cutoff_enforcement_starts_on: "2026-10-16"
      }, now: now).call

      export = ReportExport.create!(
        export_type: "payroll_time_summary",
        readiness_status: "complete",
        state: "active",
        start_date: Date.new(2026, 12, 16),
        end_date: Date.new(2026, 12, 31),
        checksum: Digest::SHA256.hexdigest("summary"),
        generated_at: now,
        last_downloaded_at: now
      )

      # Refused without explicit accounting confirmation
      expect do
        transitions.activate(
          request_id: SecureRandom.uuid,
          reason: "Without confirmation",
          external_fence_request: fence_request,
          account_for_in_flight: false
        )
      end.to raise_error(Payroll::PeriodOwnershipFence::Error) do |error|
        expect(error.code).to eq("external_in_flight_unaccounted")
        expect(error.details[:unaccounted_categories]).to contain_exactly("pending_finalizers", "in_flight_imports")
      end

      # Succeeds with explicit accounting confirmation and marks summary export stale
      result = transitions.activate(
        request_id: SecureRandom.uuid,
        reason: "Confirmed accounting of fenced pending finalizer and summary export",
        external_fence_request: fence_request,
        account_for_in_flight: true
      )
      expect(result.verification["in_flight"]["pending_finalizers"]).to eq("observed" => 1, "accounted" => 1)
      expect(result.verification["in_flight"]["in_flight_imports"]).to eq("observed" => 1, "accounted" => 1)
      expect(export.reload.state).to eq("stale")
    end
  end

  describe "boundary overlap, date validation, and stale generation protection" do
    it "refuses non-1st/16th dates and past dates" do
      expect do
        transitions.activate(
          request_id: SecureRandom.uuid,
          reason: "Bad day",
          external_fence_request: fence_request("native_effective_on" => "2026-12-17")
        )
      end.to raise_error(Payroll::PeriodOwnershipFence::Error) { |e| expect(e.code).to eq("invalid_effective_date") }

      expect do
        transitions.activate(
          request_id: SecureRandom.uuid,
          reason: "Past date",
          external_fence_request: fence_request("native_effective_on" => "2026-12-01")
        )
      end.to raise_error(Payroll::PeriodOwnershipFence::Error) { |e| expect(e.code).to eq("invalid_effective_date") }
    end

    it "refuses boundary_overlaps_pay_period when an existing batch spans native_effective_on" do
      create(:payroll_batch, start_date: Date.new(2026, 12, 10), end_date: Date.new(2026, 12, 20))

      expect do
        transitions.activate(
          request_id: SecureRandom.uuid,
          reason: "Overlaps existing batch",
          external_fence_request: fence_request
        )
      end.to raise_error(Payroll::PeriodOwnershipFence::Error) do |error|
        expect(error.code).to eq("boundary_overlaps_pay_period")
        expect(error.status).to eq(:conflict)
      end
    end

    it "refuses stale activation generation (<= applied) and records stale_generation_rejected" do
      transitions.activate(
        request_id: SecureRandom.uuid,
        reason: "Gen 1 activation",
        external_fence_request: fence_request("activation_generation" => 1)
      )

      expect do
        transitions.activate(
          request_id: SecureRandom.uuid,
          reason: "Stale retry at gen 1",
          external_fence_request: fence_request("activation_generation" => 1, "fence_nonce" => SecureRandom.hex(16))
        )
      end.to raise_error(Payroll::PeriodOwnershipFence::Error) do |error|
        expect(error.code).to eq("stale_fence_generation")
        expect(error.status).to eq(:conflict)
      end

      expect(PayrollPeriodOwnershipFenceEvent.last.event_type).to eq("stale_generation_rejected")
    end

    it "verifies signed external_release, rejects tampered/stale releases, and prevents delayed release from reopening newer activation" do
      # Gen 1: activate
      transitions.activate(
        request_id: SecureRandom.uuid,
        reason: "Gen 1 activation",
        external_fence_request: fence_request("activation_generation" => 1)
      )

      # Invalid signature rejected
      expect do
        transitions(at: now + 2.hours).release(
          request_id: SecureRandom.uuid,
          reason: "Wrong signature",
          external_release: signed_release({}, secret: "wrong-secret")
        )
      end.to raise_error(Payroll::PeriodOwnershipFence::Error) { |e| expect(e.code).to eq("external_release_signature_invalid") }

      # Tampered checksum rejected
      tampered = signed_release
      tampered["native_in_flight"]["open_shifts"] = 0
      tampered["checksum"] = Digest::SHA256.hexdigest("tampered")
      expect do
        transitions(at: now + 2.hours).release(
          request_id: SecureRandom.uuid,
          reason: "Tampered checksum",
          external_release: tampered
        )
      end.to raise_error(Payroll::PeriodOwnershipFence::Error) { |e| expect(e.code).to eq("external_release_checksum_invalid") }

      # Non-zero native_in_flight rejected
      expect do
        transitions(at: now + 2.hours).release(
          request_id: SecureRandom.uuid,
          reason: "Open native shifts remain",
          external_release: signed_release({ "native_in_flight" => { "open_shifts" => 1, "unclosed_native_periods" => 0, "uncovered_native_shifts" => 0 } })
        )
      end.to raise_error(Payroll::PeriodOwnershipFence::Error) { |e| expect(e.code).to eq("native_in_flight_unaccounted") }

      # Valid gen 2 release succeeds
      gen2_release = signed_release({ "activation_generation" => 2 })
      release_result = transitions(at: now + 2.hours).release(
        request_id: SecureRandom.uuid,
        reason: "Verified rollback to legacy",
        external_release: gen2_release
      )
      expect(release_result.fence.state).to eq("legacy_open")
      expect(release_result.fence.activation_generation).to eq(2)
      expect(described_class.work_date_fenced?(work_date: effective_on, lock: nil)).to be(false)

      # Gen 3: re-activate
      transitions(at: now + 3.hours).activate(
        request_id: SecureRandom.uuid,
        reason: "Gen 3 re-activation",
        external_fence_request: fence_request("activation_generation" => 3, "fence_nonce" => SecureRandom.hex(16))
      )
      expect(described_class.work_date_fenced?(work_date: effective_on, lock: nil)).to be(true)

      # Delayed/replayed gen 2 release MUST NOT reopen gen 3 fence!
      expect do
        transitions(at: now + 4.hours).release(
          request_id: SecureRandom.uuid,
          reason: "Delayed gen 2 release replay",
          external_release: gen2_release
        )
      end.to raise_error(Payroll::PeriodOwnershipFence::Error) do |error|
        expect(error.code).to eq("stale_fence_generation")
        expect(error.status).to eq(:conflict)
      end
      expect(PayrollPeriodOwnershipFence.find(1).state).to eq("fenced")
      expect(PayrollPeriodOwnershipFence.find(1).activation_generation).to eq(3)
      expect(PayrollPeriodOwnershipFenceEvent.last.event_type).to eq("stale_generation_rejected")
    end
  end

  describe "FOR SHARE / FOR UPDATE concurrency serialization" do
    around do |example|
      self.use_transactional_tests = false
      example.run
    ensure
      conn = ActiveRecord::Base.connection
      conn.execute("DROP TRIGGER IF EXISTS payroll_period_ownership_fence_events_append_only ON payroll_period_ownership_fence_events")
      conn.execute("DROP TRIGGER IF EXISTS payroll_period_ownership_fences_lifecycle ON payroll_period_ownership_fences")
      conn.execute("DELETE FROM payroll_period_ownership_fence_events")
      conn.execute("DELETE FROM payroll_period_ownership_fences")
      conn.execute(PayrollPeriodOwnershipFenceGuards.schema_sql)
      AuditLog.where(auditable_type: "PayrollPeriodOwnershipFenceEvent").delete_all
      User.where(id: admin.id).delete_all
      self.use_transactional_tests = true
    end

    it "serializes concurrent writers behind an in-flight fence activation so no write slips past the commit" do
      admin_id = admin.id
      locked = Queue.new
      proceed = Queue.new
      writer_result = nil

      activator = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          ActiveRecord::Base.transaction do
            described_class.acquire_exclusive_lock!
            locked << :acquired
            proceed.pop
            fence = PayrollPeriodOwnershipFence.create!(
              id: 1,
              source_key: "aire_services",
              source_connection_uuid: connection_uuid,
              state: "fenced",
              native_effective_on: effective_on,
              activation_generation: 1,
              fence_nonce: nonce,
              fenced_at: now,
              accounted_at: now,
              proof_checksum: Digest::SHA256.hexdigest("concurrent"),
              in_flight_accounting: {},
              updated_by_user_id: admin_id
            )
            fence
          end
        end
      end

      locked.pop

      writer = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          ActiveRecord::Base.transaction do
            described_class.require_work_date_writable!(work_date: effective_on)
            writer_result = :allowed
          end
        rescue Payroll::PeriodOwnershipFence::PeriodOwnedByNative => e
          writer_result = e.code
        end
      end

      # Give writer thread time to block on pg_advisory_xact_lock_shared
      sleep 0.1
      expect(writer_result).to be_nil

      # Commit activation; writer unblocks, reads FOR SHARE, and is refused!
      proceed << :commit
      activator.join
      writer.join

      expect(writer_result).to eq("period_owned_by_native_timekeeping")
    end
  end
end
