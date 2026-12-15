# frozen_string_literal: true

require "rails_helper"
require "openssl"
require Rails.root.join("db/migrate/support/payroll_period_ownership_fence_guards").to_s

RSpec.describe Payroll::PeriodOwnershipFence do
  include ActiveSupport::Testing::TimeHelpers

  after { travel_back }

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

  # Ungranted shared request on the fence's advisory key, seen from this connection.
  def writer_waiting_on_fence_lock?
    ActiveRecord::Base.connection.select_value(<<~SQL.squish)
      SELECT EXISTS (
        SELECT 1 FROM pg_locks
        WHERE locktype = 'advisory' AND NOT granted AND mode = 'ShareLock'
          AND classid = 0 AND objid = #{described_class::ADVISORY_LOCK_KEY}
      )
    SQL
  end

  # A second database session with the exact parameters Rails connected with (host, port, user,
  # password), so it works over the local socket and over TCP in CI.
  def separate_pg_session
    PG.connect(ActiveRecord::Base.connection.raw_connection.conninfo_hash.reject { |_key, value| value.nil? || value == "" })
  end

  def wait_until(timeout: 5)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
    until yield
      return false if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

      sleep 0.02
    end
    true
  end

  describe "dark-gate feature flag" do
    it "defaults to disabled unless PAYROLL_PERIOD_OWNERSHIP_FENCE_ENABLED=true" do
      expect(described_class.enabled?(env: {})).to be(false)
      expect(described_class.enabled?(env: { "PAYROLL_PERIOD_OWNERSHIP_FENCE_ENABLED" => "false" })).to be(false)
      expect(described_class.enabled?(env: { "PAYROLL_PERIOD_OWNERSHIP_FENCE_ENABLED" => "true" })).to be(true)
    end

    it "treats an unrecognized value as dark instead of letting Rails' boolean cast open the gate" do
      %w[disabled off no 1 yes on enabled].each do |value|
        expect(described_class.enabled?(env: { "PAYROLL_PERIOD_OWNERSHIP_FENCE_ENABLED" => value })).to be(false), value
      end
      expect(described_class.enabled?(env: { "PAYROLL_PERIOD_OWNERSHIP_FENCE_ENABLED" => " TRUE " })).to be(true)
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

      expect(proof["checksum"]).to match(/\A[0-9a-f]{64}\z/)
      expect(proof["signature"]).to match(/\A[0-9a-f]{64}\z/)

      # Stored event payload omits signature
      expect(result.event.payload).not_to have_key("signature")
      expect(result.event.proof_checksum).to eq(proof["checksum"])
    end

    it "matches hardcoded cross-repo Payroll golden vectors for both activation proof and literal Payroll external_release fixture" do
      golden_secret = "golden-cross-repo-fence-secret-v1-32bytes"
      golden_env = { "PAYROLL_SHARED_SECRET" => golden_secret }
      golden_uuid = "11111111-2222-3333-4444-555555555555"
      golden_nonce = "0123456789abcdef0123456789abcdef"
      golden_at = Time.utc(2026, 12, 10, 0, 0, 0)

      # Precomputed with Cornerstone Payroll's TimeTracking::CanonicalPayload
      # (not recomputed via Payroll::CanonicalPayload here).
      expected_activation_checksum = "5037267ef88f7ff571ad36cbc182767038df7f81328f5c939e927d8e92a87240"
      expected_activation_signature = "8fdc924e95743ab3f30f4f548ef15ff1da389a55b2912b8bdeee99f4cf1ab71b"

      activation_result = transitions(at: golden_at, custom_env: golden_env).activate(
        request_id: SecureRandom.uuid,
        reason: "Golden cross-repo vector activation",
        external_fence_request: {
          "contract_version" => 1,
          "direction" => "activate_native",
          "source_key" => "aire_services",
          "source_connection_uuid" => golden_uuid,
          "native_effective_on" => "2026-12-16",
          "activation_generation" => 1,
          "fence_nonce" => golden_nonce,
          "required_in_flight_categories" => Payroll::PeriodOwnershipFence::Proof::IN_FLIGHT_CATEGORIES,
          "external_proof_required" => true
        },
        precreated_drafts: 2
      )

      expect(activation_result.verification["checksum"]).to eq(expected_activation_checksum)
      expect(activation_result.verification["signature"]).to eq(expected_activation_signature)
      expect(activation_result.fence.proof_checksum).to eq(expected_activation_checksum)

      # Literal JSON fixture matching Cornerstone Payroll's ExternalProof.release_payload output verbatim.
      literal_payroll_release_json = <<~JSON
        {
          "contract_version": 1,
          "direction": "release_external",
          "source_key": "aire_services",
          "source_connection_uuid": "11111111-2222-3333-4444-555555555555",
          "native_effective_on": "2026-12-16",
          "activation_generation": 2,
          "fence_nonce": "fedcba9876543210fedcba9876543210",
          "native_writer_fenced": true,
          "native_fenced_at": "2026-12-10T01:00:00Z",
          "native_in_flight": {
            "open_shifts": 0,
            "unclosed_native_periods": 0,
            "uncovered_native_shifts": 0
          },
          "released_at": "2026-12-10T01:05:00Z",
          "checksum": "db2aed6f64bb497dc3edcbfd2818d2e3fc4f19782b25c1ec427271d77e2e11ec",
          "signature": "21dc4cd4497459bee4611e7e7f2be11d2f56a4006cc67d48e4cf1b7e7ec0d156"
        }
      JSON

      release_result = transitions(at: Time.utc(2026, 12, 10, 1, 6, 0), custom_env: golden_env).release(
        request_id: SecureRandom.uuid,
        reason: "Verify literal Payroll external_release fixture",
        external_release: JSON.parse(literal_payroll_release_json)
      )

      expect(release_result.fence.state).to eq("legacy_open")
      expect(release_result.fence.activation_generation).to eq(2)
      expect(release_result.fence.release_checksum).to eq("db2aed6f64bb497dc3edcbfd2818d2e3fc4f19782b25c1ec427271d77e2e11ec")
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

    it "refuses activation with 409 post_boundary_time_exists when finished entries exist on or after native_effective_on, while allowing pre-boundary entries" do
      # Pre-boundary finished shift (effective_on - 1): allowed!
      create(:time_entry, user: employee, time_category: category,
             work_date: effective_on - 1.day,
             start_time: guam.local(2026, 12, 15, 8),
             end_time: guam.local(2026, 12, 15, 16),
             hours: 8, status: "completed", entry_method: "manual",
             approval_status: "approved", approved_by: admin, approved_at: now)

      # Finished entries on native_effective_on and native_effective_on + 1: MUST block!
      boundary_entry = create(:time_entry, user: employee, time_category: category,
                              work_date: effective_on,
                              start_time: guam.local(2026, 12, 16, 8),
                              end_time: guam.local(2026, 12, 16, 12),
                              hours: 4, status: "completed", entry_method: "clock",
                              clock_in_at: guam.local(2026, 12, 16, 8),
                              clock_out_at: guam.local(2026, 12, 16, 12),
                              approval_status: "approved", approved_by: admin, approved_at: now)
      future_entry = create(:time_entry, user: employee, time_category: category,
                            work_date: effective_on + 1.day,
                            start_time: guam.local(2026, 12, 17, 9),
                            end_time: guam.local(2026, 12, 17, 17),
                            hours: 8, status: "completed", entry_method: "manual",
                            approval_status: "pending")

      # Local inventory surfaces post_boundary_time_entries outside the 6-category v1 in_flight hash
      inspection = Payroll::PeriodOwnershipFence::Presenter.inventory(native_effective_on: effective_on.iso8601, now: now)
      expect(inspection[:in_flight].keys).to match_array(Payroll::PeriodOwnershipFence::Proof::IN_FLIGHT_CATEGORIES)
      expect(inspection[:post_boundary_time_entries]).to eq(2)

      expect do
        transitions.activate(
          request_id: SecureRandom.uuid,
          reason: "Attempt fence while finished post-boundary entries exist",
          external_fence_request: fence_request,
          account_for_in_flight: true
        )
      end.to raise_error(Payroll::PeriodOwnershipFence::Error) do |error|
        expect(error.code).to eq("post_boundary_time_exists")
        expect(error.status).to eq(:conflict)
        expect(error.details[:post_boundary_time_entries]).to eq(2)
        expect(error.details[:time_entry_ids]).to eq([ boundary_entry.id, future_entry.id ])
      end

      expect(PayrollPeriodOwnershipFence.count).to eq(0)
      event = PayrollPeriodOwnershipFenceEvent.last
      expect(event.event_type).to eq("activation_refused")
      expect(event.refusal_code).to eq("post_boundary_time_exists")
      expect(event.payload["time_entry_ids"]).to eq([ boundary_entry.id, future_entry.id ])

      # Removing the post-boundary entries while keeping the pre-boundary entry succeeds cleanly!
      boundary_entry.destroy!
      future_entry.destroy!

      result = transitions.activate(
        request_id: SecureRandom.uuid,
        reason: "Clean activation with only pre-boundary entries",
        external_fence_request: fence_request
      )
      expect(result.fence.state).to eq("fenced")
      expect(result.verification["in_flight"].keys).to match_array(Payroll::PeriodOwnershipFence::Proof::IN_FLIGHT_CATEGORIES)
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
      tampered["checksum"] = Digest::SHA256.hexdigest("tampered")
      expect do
        transitions(at: now + 2.hours).release(
          request_id: SecureRandom.uuid,
          reason: "Tampered checksum",
          external_release: tampered
        )
      end.to raise_error(Payroll::PeriodOwnershipFence::Error) { |e| expect(e.code).to eq("external_release_checksum_invalid") }

      # A signed timestamp changed to another valid time, with the old checksum and
      # signature kept, must fail: the proof binds released_at.
      retimed = signed_release
      retimed["released_at"] = (now + 1.hour + 10.minutes).utc.iso8601
      expect do
        transitions(at: now + 2.hours).release(
          request_id: SecureRandom.uuid,
          reason: "Retimed release",
          external_release: retimed
        )
      end.to raise_error(Payroll::PeriodOwnershipFence::Error) { |e| expect(e.code).to eq("external_release_checksum_invalid") }

      # Both timestamps validly re-signed, but released_at precedes native_fenced_at.
      expect do
        transitions(at: now + 2.hours).release(
          request_id: SecureRandom.uuid,
          reason: "Release before native fence",
          external_release: signed_release({
            "native_fenced_at" => (now + 1.hour + 5.minutes).utc.iso8601,
            "released_at" => (now + 1.hour).utc.iso8601
          })
        )
      end.to raise_error(Payroll::PeriodOwnershipFence::Error) do |error|
        expect(error.code).to eq("external_release_invalid")
        expect(error.message).to include("released_at")
      end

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

    it "rejects activation_generation above PostgreSQL int4 max with 422 on both activate and release without RangeError" do
      overflow_gen = Payroll::PeriodOwnershipFence::MAX_GENERATION + 1

      expect do
        transitions.activate(
          request_id: SecureRandom.uuid,
          reason: "Oversized activation generation",
          external_fence_request: fence_request("activation_generation" => overflow_gen)
        )
      end.to raise_error(Payroll::PeriodOwnershipFence::Error) do |error|
        expect(error.code).to eq("invalid_fence_request")
        expect(error.status).to eq(:unprocessable_entity)
      end
      expect(PayrollPeriodOwnershipFence.count).to eq(0)
      expect(PayrollPeriodOwnershipFenceEvent.last.refusal_code).to eq("invalid_fence_request")

      # Activate cleanly at gen 1, then send oversized generation on release
      transitions.activate(
        request_id: SecureRandom.uuid,
        reason: "Clean gen 1 activation",
        external_fence_request: fence_request("activation_generation" => 1)
      )

      expect do
        transitions(at: now + 2.hours).release(
          request_id: SecureRandom.uuid,
          reason: "Oversized release generation",
          external_release: signed_release({ "activation_generation" => overflow_gen })
        )
      end.to raise_error(Payroll::PeriodOwnershipFence::Error) do |error|
        expect(error.code).to eq("external_release_invalid")
        expect(error.status).to eq(:unprocessable_entity)
      end
      expect(PayrollPeriodOwnershipFence.find(1).state).to eq("fenced")
      expect(PayrollPeriodOwnershipFenceEvent.last.refusal_code).to eq("external_release_invalid")
    end

    it "refuses absurd activation generation jumps (> last_applied + 5) with 422 while allowing legitimate abort/retry gaps like 0 -> 3" do
      expect do
        transitions.activate(
          request_id: SecureRandom.uuid,
          reason: "Typo generation 10",
          external_fence_request: fence_request("activation_generation" => 10)
        )
      end.to raise_error(Payroll::PeriodOwnershipFence::Error) do |error|
        expect(error.code).to eq("generation_jump_too_large")
        expect(error.status).to eq(:unprocessable_entity)
        expect(error.details).to include(
          current_generation: 0,
          baseline_generation: 0,
          request_generation: 10,
          max_generation_jump: 5
        )
      end
      expect(PayrollPeriodOwnershipFence.count).to eq(0)
      expect(PayrollPeriodOwnershipFenceEvent.last.refusal_code).to eq("generation_jump_too_large")

      # Typo refusal at 10 MUST NOT advance the baseline, so 12 is still refused
      expect do
        transitions.activate(
          request_id: SecureRandom.uuid,
          reason: "Follow-up jump 12 after rejected typo 10",
          external_fence_request: fence_request("activation_generation" => 12, "fence_nonce" => SecureRandom.hex(16))
        )
      end.to raise_error(Payroll::PeriodOwnershipFence::Error) do |error|
        expect(error.code).to eq("generation_jump_too_large")
        expect(error.status).to eq(:unprocessable_entity)
        expect(error.details).to include(current_generation: 0, baseline_generation: 0, request_generation: 12)
      end

      # Legitimate Payroll abort/retry gap 0 -> 3 succeeds cleanly
      result = transitions.activate(
        request_id: SecureRandom.uuid,
        reason: "Activation after Payroll abort/retry",
        external_fence_request: fence_request("activation_generation" => 3)
      )
      expect(result.fence.activation_generation).to eq(3)

      # Jump of +6 from 3 -> 9 is refused
      expect do
        transitions.activate(
          request_id: SecureRandom.uuid,
          reason: "Typo jump 3 -> 9",
          external_fence_request: fence_request("activation_generation" => 9, "fence_nonce" => SecureRandom.hex(16))
        )
      end.to raise_error(Payroll::PeriodOwnershipFence::Error) do |error|
        expect(error.code).to eq("generation_jump_too_large")
        expect(error.status).to eq(:unprocessable_entity)
        expect(error.details).to include(current_generation: 3, baseline_generation: 3, request_generation: 9)
      end
    end

    it "advances the +5 baseline across repeated refused activations (1 -> 3 -> 5 -> 7 -> 9) without a fence row while ignoring typo and invalid refusals" do
      # Typo jump 0 -> 10 is refused and does not advance the baseline (12 still fails)
      expect do
        transitions.activate(
          request_id: SecureRandom.uuid,
          reason: "Initial typo jump 10",
          external_fence_request: fence_request("activation_generation" => 10)
        )
      end.to raise_error(Payroll::PeriodOwnershipFence::Error) do |error|
        expect(error.code).to eq("generation_jump_too_large")
        expect(error.details).to include(current_generation: 0, baseline_generation: 0, request_generation: 10)
      end

      expect do
        transitions.activate(
          request_id: SecureRandom.uuid,
          reason: "Subsequent jump 12 after typo 10",
          external_fence_request: fence_request("activation_generation" => 12, "fence_nonce" => SecureRandom.hex(16))
        )
      end.to raise_error(Payroll::PeriodOwnershipFence::Error) do |error|
        expect(error.code).to eq("generation_jump_too_large")
        expect(error.details).to include(current_generation: 0, baseline_generation: 0, request_generation: 12)
      end

      # Post-boundary time entry causes repeated operational refusals at generations 1, 3, 5, 7 with no fence row
      blocking_entry = create(:time_entry, user: employee, time_category: category,
                              work_date: effective_on,
                              start_time: guam.local(2026, 12, 16, 8),
                              end_time: guam.local(2026, 12, 16, 12),
                              hours: 4, status: "completed", entry_method: "manual",
                              approval_status: "approved", approved_by: admin, approved_at: now)

      [ 1, 3, 5, 7 ].each do |gen|
        expect do
          transitions.activate(
            request_id: SecureRandom.uuid,
            reason: "Refused activation attempt at gen #{gen}",
            external_fence_request: fence_request("activation_generation" => gen, "fence_nonce" => SecureRandom.hex(16))
          )
        end.to raise_error(Payroll::PeriodOwnershipFence::Error) do |error|
          expect(error.code).to eq("post_boundary_time_exists")
          expect(error.status).to eq(:conflict)
        end
        expect(PayrollPeriodOwnershipFence.count).to eq(0)
      end

      # Invalid effective date at gen 11 does NOT advance baseline past 7
      expect do
        transitions.activate(
          request_id: SecureRandom.uuid,
          reason: "Invalid date at gen 11",
          external_fence_request: fence_request(
            "activation_generation" => 11,
            "native_effective_on" => "2026-12-17",
            "fence_nonce" => SecureRandom.hex(16)
          )
        )
      end.to raise_error(Payroll::PeriodOwnershipFence::Error) { |e| expect(e.code).to eq("invalid_effective_date") }

      expect do
        transitions.activate(
          request_id: SecureRandom.uuid,
          reason: "Jump to 13 after invalid date at 11",
          external_fence_request: fence_request("activation_generation" => 13, "fence_nonce" => SecureRandom.hex(16))
        )
      end.to raise_error(Payroll::PeriodOwnershipFence::Error) do |error|
        expect(error.code).to eq("generation_jump_too_large")
        expect(error.details).to include(current_generation: 0, baseline_generation: 7, request_generation: 13)
      end

      # A different source_connection_uuid cannot reuse this connection's baseline
      expect do
        transitions.activate(
          request_id: SecureRandom.uuid,
          reason: "Unrelated connection tries gen 7",
          external_fence_request: fence_request(
            "source_connection_uuid" => SecureRandom.uuid,
            "activation_generation" => 7,
            "fence_nonce" => SecureRandom.hex(16)
          )
        )
      end.to raise_error(Payroll::PeriodOwnershipFence::Error) do |error|
        expect(error.code).to eq("generation_jump_too_large")
        expect(error.details).to include(current_generation: 0, baseline_generation: 0, request_generation: 7)
      end

      # Clear the blocking entry and succeed cleanly at generation 9
      blocking_entry.destroy!

      result = transitions.activate(
        request_id: SecureRandom.uuid,
        reason: "Clean activation at gen 9 after clearing post-boundary entry",
        external_fence_request: fence_request("activation_generation" => 9, "fence_nonce" => SecureRandom.hex(16))
      )
      expect(result.fence.state).to eq("fenced")
      expect(result.fence.activation_generation).to eq(9)
    end

    it "still allows generation 1 to succeed immediately after a rejected 0 -> 10 -> 12 typo sequence" do
      [ 10, 12 ].each do |gen|
        expect do
          transitions.activate(
            request_id: SecureRandom.uuid,
            reason: "Rejected typo jump #{gen}",
            external_fence_request: fence_request("activation_generation" => gen, "fence_nonce" => SecureRandom.hex(16))
          )
        end.to raise_error(Payroll::PeriodOwnershipFence::Error) do |error|
          expect(error.code).to eq("generation_jump_too_large")
          expect(error.details).to include(current_generation: 0, baseline_generation: 0, request_generation: gen)
        end
      end

      result = transitions.activate(
        request_id: SecureRandom.uuid,
        reason: "Valid gen 1 activation after rejected typos",
        external_fence_request: fence_request("activation_generation" => 1, "fence_nonce" => SecureRandom.hex(16))
      )
      expect(result.fence.state).to eq("fenced")
      expect(result.fence.activation_generation).to eq(1)
    end

    it "refuses reusing a stale_generation_rejected request_id across activate and release with 409 request_reused" do
      transitions.activate(
        request_id: SecureRandom.uuid,
        reason: "Gen 1 activation",
        external_fence_request: fence_request("activation_generation" => 1)
      )

      stale_activate_request_id = SecureRandom.uuid
      stale_nonce = SecureRandom.hex(16)
      expect do
        transitions.activate(
          request_id: stale_activate_request_id,
          reason: "Stale activate gen 1",
          external_fence_request: fence_request("activation_generation" => 1, "fence_nonce" => stale_nonce)
        )
      end.to raise_error(Payroll::PeriodOwnershipFence::Error) { |e| expect(e.code).to eq("stale_fence_generation") }

      # Replaying the identical operation on the SAME step (activate) replays the stale refusal
      expect do
        transitions.activate(
          request_id: stale_activate_request_id,
          reason: "Stale activate gen 1 replay",
          external_fence_request: fence_request("activation_generation" => 1, "fence_nonce" => stale_nonce)
        )
      end.to raise_error(Payroll::PeriodOwnershipFence::Error) do |error|
        expect(error.code).to eq("stale_fence_generation")
        expect(error.details[:replayed_refusal]).to be(true)
      end

      # Reusing that same request_id on release (even with matching generation 1) MUST return 409 request_reused!
      expect do
        transitions(at: now + 2.hours).release(
          request_id: stale_activate_request_id,
          reason: "Cross-step reuse on release",
          external_release: signed_release({ "activation_generation" => 1 })
        )
      end.to raise_error(Payroll::PeriodOwnershipFence::Error) do |error|
        expect(error.code).to eq("request_reused")
        expect(error.status).to eq(:conflict)
      end

      # And reusing a stale release request_id on activate MUST also return 409 request_reused!
      stale_release_request_id = SecureRandom.uuid
      expect do
        transitions(at: now + 2.hours).release(
          request_id: stale_release_request_id,
          reason: "Stale release gen 1",
          external_release: signed_release({ "activation_generation" => 1 })
        )
      end.to raise_error(Payroll::PeriodOwnershipFence::Error) { |e| expect(e.code).to eq("stale_fence_generation") }

      expect do
        transitions(at: now + 2.hours).activate(
          request_id: stale_release_request_id,
          reason: "Cross-step reuse on activate",
          external_fence_request: fence_request("activation_generation" => 1, "fence_nonce" => SecureRandom.hex(16))
        )
      end.to raise_error(Payroll::PeriodOwnershipFence::Error) do |error|
        expect(error.code).to eq("request_reused")
        expect(error.status).to eq(:conflict)
      end
    end
  end

  describe "request replay fingerprint" do
    def activate_with(request_id, request, **options)
      transitions.activate(request_id: request_id, reason: "Fingerprint check", external_fence_request: request, **options)
    end

    it "replays only an identical operation and refuses the same request_id with a changed nonce or accounting input" do
      request_id = SecureRandom.uuid
      request = fence_request
      applied = activate_with(request_id, request)

      replay = activate_with(request_id, request)
      expect(replay.replayed).to be(true)
      expect(replay.event.id).to eq(applied.event.id)
      expect(replay.verification["fence_nonce"]).to eq(nonce)

      [
        [ fence_request("fence_nonce" => SecureRandom.hex(16)), {} ],
        [ request, { account_for_in_flight: true } ],
        [ request, { precreated_drafts: 1 } ]
      ].each do |changed_request, options|
        expect { activate_with(request_id, changed_request, **options) }
          .to raise_error(Payroll::PeriodOwnershipFence::Error) { |e| expect([ e.code, e.status ]).to eq([ "request_reused", :conflict ]) }
      end
    end

    it "refuses a release retry whose signed payload changed instead of acknowledging the original" do
      activate_with(SecureRandom.uuid, fence_request)
      request_id = SecureRandom.uuid
      release = signed_release
      applied = transitions(at: now + 2.hours).release(request_id: request_id, reason: "Release", external_release: release)

      replay = transitions(at: now + 2.hours).release(request_id: request_id, reason: "Retry", external_release: release)
      expect([ replay.replayed, replay.event.id ]).to eq([ true, applied.event.id ])

      other = signed_release({ "released_at" => (now + 1.hour + 6.minutes).utc.iso8601 })
      expect do
        transitions(at: now + 2.hours).release(request_id: request_id, reason: "Changed", external_release: other)
      end.to raise_error(Payroll::PeriodOwnershipFence::Error) { |e| expect(e.code).to eq("request_reused") }
    end

    it "replays a refusal with the original code even when the submitted date differs from the fence's date" do
      activate_with(SecureRandom.uuid, fence_request)
      request_id = SecureRandom.uuid
      mismatched = signed_release({ "native_effective_on" => "2026-12-31" })

      2.times do |attempt|
        expect do
          transitions(at: now + 2.hours).release(request_id: request_id, reason: "Mismatch #{attempt}", external_release: mismatched)
        end.to raise_error(Payroll::PeriodOwnershipFence::Error) do |error|
          expect(error.code).to eq("external_release_mismatch")
          expect(error.details[:replayed_refusal]).to be(true) if attempt.positive?
        end
      end

      changed = signed_release({ "native_effective_on" => "2026-12-31" })
      expect do
        transitions(at: now + 2.hours).release(request_id: request_id, reason: "Changed", external_release: changed)
      end.to raise_error(Payroll::PeriodOwnershipFence::Error) { |e| expect(e.code).to eq("request_reused") }
    end
  end

  describe "strict request typing" do
    it "accepts only a JSON boolean for account_for_in_flight (omission defaults to false, explicit null is refused)" do
      [ nil, "disabled", "false", "true", 1, 0, [], {} ].each do |bad|
        expect do
          transitions.activate(request_id: SecureRandom.uuid, reason: "Typed", external_fence_request: fence_request, account_for_in_flight: bad)
        end.to raise_error(Payroll::PeriodOwnershipFence::Error) { |e| expect(e.code).to eq("invalid_fence_request") }, bad.inspect
      end
      expect(PayrollPeriodOwnershipFenceEvent.count).to eq(0)
    end

    it "treats an omitted account_for_in_flight as false: unaccounted work refuses, and an explicit true then succeeds" do
      ReportExport.create!(export_type: "payroll_time_summary", readiness_status: "complete", state: "active",
        start_date: effective_on, end_date: effective_on + 15.days, checksum: Digest::SHA256.hexdigest("summary"),
        generated_at: now, last_downloaded_at: now)

      expect do
        transitions.activate(request_id: SecureRandom.uuid, reason: "Omitted", external_fence_request: fence_request)
      end.to raise_error(Payroll::PeriodOwnershipFence::Error) do |error|
        expect([ error.code, error.status ]).to eq([ "external_in_flight_unaccounted", :conflict ])
        expect(error.details[:unaccounted_categories]).to eq([ "in_flight_imports" ])
      end

      result = transitions.activate(request_id: SecureRandom.uuid, reason: "Explicit", external_fence_request: fence_request,
                                    account_for_in_flight: true)
      expect(result.verification["in_flight"]["in_flight_imports"]).to eq("observed" => 1, "accounted" => 1)
    end

    it "keeps the submitted JSON type in the replay fingerprint, so false, nil and {} are different requests" do
      request_id = SecureRandom.uuid
      expect do
        transitions.activate(request_id: request_id, reason: "First", external_fence_request: {})
      end.to raise_error(Payroll::PeriodOwnershipFence::Error) { |e| expect(e.code).to eq("invalid_fence_request") }

      [ false, nil, [], "x" ].each do |different|
        expect do
          transitions.activate(request_id: request_id, reason: "Retry", external_fence_request: different)
        end.to raise_error(Payroll::PeriodOwnershipFence::Error) { |e| expect(e.code).to eq("request_reused") }, different.inspect
      end
      expect do
        transitions.activate(request_id: request_id, reason: "Identical", external_fence_request: {})
      end.to raise_error(Payroll::PeriodOwnershipFence::Error) do |error|
        expect(error.code).to eq("invalid_fence_request")
        expect(error.details[:replayed_refusal]).to be(true)
      end
    end
  end

  describe "late replay of an older request" do
    it "returns the original event beside the current fence, with no proof once that generation is released" do
      request_id = SecureRandom.uuid
      request = fence_request
      applied = transitions.activate(request_id: request_id, reason: "Activate", external_fence_request: request)
      transitions(at: now + 2.hours).release(request_id: SecureRandom.uuid, reason: "Release", external_release: signed_release)

      replay = transitions(at: now + 3.hours).activate(request_id: request_id, reason: "Delayed retry", external_fence_request: request)

      expect(replay.replayed).to be(true)
      expect(replay.event.id).to eq(applied.event.id)
      expect(replay.event).to have_attributes(event_type: "activation_applied", to_state: "fenced", activation_generation: 1)
      expect(replay.fence).to have_attributes(state: "legacy_open", activation_generation: 2)
      expect(replay.verification).to be_nil
    end
  end

  describe "generation baseline ordering" do
    it "does not count a request refused for an invalid date, even when the shared secret is also missing" do
      expect do
        transitions(custom_env: {}).activate(
          request_id: SecureRandom.uuid, reason: "Bad date, no secret",
          external_fence_request: fence_request("activation_generation" => 5, "native_effective_on" => "2026-12-17")
        )
      end.to raise_error(Payroll::PeriodOwnershipFence::Error) { |e| expect(e.code).to eq("invalid_effective_date") }

      expect do
        transitions.activate(
          request_id: SecureRandom.uuid, reason: "Jump after invalid date",
          external_fence_request: fence_request("activation_generation" => 10)
        )
      end.to raise_error(Payroll::PeriodOwnershipFence::Error) do |error|
        expect(error.code).to eq("generation_jump_too_large")
        expect(error.details[:baseline_generation]).to eq(0)
      end
    end

    it "still advances the baseline for a valid request refused only because the secret is missing" do
      expect do
        transitions(custom_env: {}).activate(
          request_id: SecureRandom.uuid, reason: "No secret yet",
          external_fence_request: fence_request("activation_generation" => 5)
        )
      end.to raise_error(Payroll::PeriodOwnershipFence::Error) { |e| expect(e.code).to eq("external_proof_unverifiable") }

      result = transitions.activate(
        request_id: SecureRandom.uuid, reason: "Secret configured",
        external_fence_request: fence_request("activation_generation" => 10)
      )
      expect(result.fence.activation_generation).to eq(10)
    end
  end

  describe "inventory details" do
    let(:inventory) { Payroll::PeriodOwnershipFence::Inventory }

    before do
      PayrollLockRollout.configure!(starts_on: "2026-10-16", actor: "spec", reason: "Configured for ownership fence spec")
    end

    def period_after_boundary(lock_mode: "scheduled", external_id: "dec-b", start_date: "2026-12-16", end_date: "2026-12-31",
                              pay_date: "2027-01-15", cutoff_at: guam.local(2027, 1, 8, 17))
      create(:payroll_calendar_period, external_pay_period_id: external_id, start_date: start_date, end_date: end_date,
        pay_date: pay_date, cutoff_at: cutoff_at, lock_mode: lock_mode,
        # A manual period starts before its enforcement date (database rule).
        cutoff_enforcement_starts_on: lock_mode == "manual" ? "2027-01-01" : "2026-10-16")
    end

    def deferred_request(period, occurred_at:, **metadata)
      AuditLog.record!(action: Payroll::LockControl::REQUESTED, actor: admin, auditable: period, event_category: "payroll",
        outcome: "deferred", occurred_at: occurred_at, metadata: { requested_action: "change" }.merge(metadata))
    end

    it "counts only periods the finalizer worker can pick up, never a manual-lock period" do
      period_after_boundary(lock_mode: "manual", external_id: "dec-manual")
      expect(inventory.pending_finalizers_count(effective_on)).to eq(0)

      period_after_boundary(external_id: "jan-a", start_date: "2027-01-01", end_date: "2027-01-15",
        pay_date: "2027-01-29", cutoff_at: guam.local(2027, 1, 22, 17))
      expect(inventory.pending_finalizers_count(effective_on)).to eq(1)
    end

    it "keeps a deferred lock-time request undelivered past the duplicate-request minute until it resolves" do
      period = period_after_boundary
      deferred_request(period, occurred_at: now - 10.minutes, requested_cutoff_at: (now + 3.days).iso8601)
      expect(inventory.undelivered_calendar_publications_count(effective_on, now: now)).to eq(1)

      requested = (now + 3.days).iso8601
      PayrollCalendarPeriodRevision.create!(payroll_calendar_period: period, schedule_version: 2, publication_id: SecureRandom.uuid,
        request_checksum: Digest::SHA256.hexdigest("v2"), published_at: now, created_at: now,
        payload: { "cutoff_at" => (now + 4.days).iso8601, "cutoff_source" => "override" })
      expect(inventory.undelivered_calendar_publications_count(effective_on, now: now)).to eq(1) # unrelated publication

      PayrollCalendarPeriodRevision.create!(payroll_calendar_period: period, schedule_version: 3, publication_id: SecureRandom.uuid,
        request_checksum: Digest::SHA256.hexdigest("v3"), published_at: now, created_at: now,
        payload: { "cutoff_at" => requested, "cutoff_source" => "override" })
      expect(inventory.undelivered_calendar_publications_count(effective_on, now: now)).to eq(0)
    end

    it "stops counting a deferred request once Cornerstone's rejection is recorded or its requested time has passed" do
      rejected = period_after_boundary
      deferred_request(rejected, occurred_at: now - 10.minutes, requested_cutoff_at: (now + 3.days).iso8601)
      expect(inventory.undelivered_calendar_publications_count(effective_on, now: now)).to eq(1)
      AuditLog.record!(action: Payroll::LockControl::REJECTED, actor: nil, actor_kind: "integration", auditable: rejected,
        event_category: "payroll", outcome: "failed", occurred_at: now - 5.minutes, metadata: { schedule_version: 2, error: "too close" })
      expect(inventory.undelivered_calendar_publications_count(effective_on, now: now)).to eq(1) # rejection names no target
      AuditLog.record!(action: Payroll::LockControl::REJECTED, actor: nil, actor_kind: "integration", auditable: rejected,
        event_category: "payroll", outcome: "failed", occurred_at: now - 4.minutes,
        metadata: { schedule_version: 2, error: "too close", cutoff_at: (now + 3.days).iso8601, cutoff_source: "override" })
      expect(inventory.undelivered_calendar_publications_count(effective_on, now: now)).to eq(0)

      expired = period_after_boundary(external_id: "jan-a", start_date: "2027-01-01", end_date: "2027-01-15",
        pay_date: "2027-01-29", cutoff_at: guam.local(2027, 1, 22, 17))
      deferred_request(expired, occurred_at: now - 3.hours, requested_cutoff_at: (now - 1.hour).iso8601)
      expect(inventory.undelivered_calendar_publications_count(effective_on, now: now)).to eq(0)
    end

    describe "cutoff-change attempts with no recorded outcome" do
      def attempt(period, occurred_at:, request_id: SecureRandom.uuid, **metadata)
        AuditLog.record!(action: Payroll::LockControl::ATTEMPTED, actor: admin, auditable: period, event_category: "payroll",
          occurred_at: occurred_at, metadata: { requested_action: "change", request_id: request_id }.merge(metadata))
        request_id
      end

      def outcome(period, outcome:, occurred_at:, request_id: nil, **metadata)
        AuditLog.record!(action: Payroll::LockControl::REQUESTED, actor: admin, auditable: period, event_category: "payroll",
          outcome: outcome, occurred_at: occurred_at,
          metadata: { requested_action: "change", request_id: request_id }.merge(metadata).compact)
      end

      def publish(period, version:, cutoff_at:, cutoff_source: "override", created_at: now)
        PayrollCalendarPeriodRevision.create!(payroll_calendar_period: period, schedule_version: version, publication_id: SecureRandom.uuid,
          request_checksum: Digest::SHA256.hexdigest("v#{version}-#{cutoff_at}"), published_at: now, created_at: created_at,
          payload: { "cutoff_at" => cutoff_at, "cutoff_source" => cutoff_source }.compact)
      end

      def reject(period, version:, cutoff_at:, cutoff_source: "override")
        AuditLog.record!(action: Payroll::LockControl::REJECTED, actor: nil, actor_kind: "integration", auditable: period,
          event_category: "payroll", outcome: "failed", occurred_at: now - 5.minutes,
          metadata: { schedule_version: version, error: "too close", cutoff_at: cutoff_at, cutoff_source: cutoff_source }.compact)
      end

      let(:requested_at) { (now + 3.days).iso8601 }

      it "clears an attempt only with an outcome carrying its own request_id, never another request's outcome" do
        period = period_after_boundary
        own = attempt(period, occurred_at: now - 10.minutes, requested_cutoff_at: requested_at)
        outcome(period, outcome: "failed", occurred_at: now - 30.minutes, request_id: SecureRandom.uuid)
        outcome(period, outcome: "failed", occurred_at: now - 9.minutes, request_id: SecureRandom.uuid)
        outcome(period, outcome: "failed", occurred_at: now - 8.minutes) # an outcome with no id at all
        expect(inventory.undelivered_calendar_publications_count(effective_on, now: now)).to eq(1)

        outcome(period, outcome: "failed", occurred_at: now - 7.minutes, request_id: own)
        expect(inventory.undelivered_calendar_publications_count(effective_on, now: now)).to eq(0)
      end

      it "keeps two attempts apart: answering one leaves the other counted" do
        period = period_after_boundary
        first = attempt(period, occurred_at: now - 20.minutes, requested_cutoff_at: requested_at)
        attempt(period, occurred_at: now - 10.minutes, requested_cutoff_at: requested_at)
        outcome(period, outcome: "failed", occurred_at: now - 5.minutes, request_id: first)

        expect(inventory.undelivered_calendar_publications_count(effective_on, now: now)).to eq(1)
      end

      it "keeps an attempt whose process died counted until a publication that matches its target arrives" do
        period = period_after_boundary
        attempt(period, occurred_at: now - 3.hours, requested_cutoff_at: requested_at, schedule_version: 1)
        expect(inventory.undelivered_calendar_publications_count(effective_on, now: now)).to eq(1)

        publish(period, version: 2, cutoff_at: (now + 4.days).iso8601) # newer version, different cutoff: unrelated
        expect(inventory.undelivered_calendar_publications_count(effective_on, now: now)).to eq(1)

        publish(period, version: 3, cutoff_at: requested_at)
        expect(inventory.undelivered_calendar_publications_count(effective_on, now: now)).to eq(0)
      end

      it "is not cleared by a matching publication that is not newer than the version it was made against" do
        period = period_after_boundary
        attempt(period, occurred_at: now - 10.minutes, requested_cutoff_at: requested_at, schedule_version: 3)
        publish(period, version: 3, cutoff_at: requested_at)
        expect(inventory.undelivered_calendar_publications_count(effective_on, now: now)).to eq(1)

        publish(period, version: 4, cutoff_at: requested_at)
        expect(inventory.undelivered_calendar_publications_count(effective_on, now: now)).to eq(0)
      end

      it "is cleared by Cornerstone's rejection of that same request, not by an unrelated rejection" do
        period = period_after_boundary
        attempt(period, occurred_at: now - 10.minutes, requested_cutoff_at: requested_at, schedule_version: 1)

        reject(period, version: 2, cutoff_at: (now + 4.days).iso8601)
        reject(period, version: 2, cutoff_at: nil)
        expect(inventory.undelivered_calendar_publications_count(effective_on, now: now)).to eq(1)

        reject(period, version: 2, cutoff_at: requested_at)
        expect(inventory.undelivered_calendar_publications_count(effective_on, now: now)).to eq(0)
      end

      it "is not cleared by a publication or rejection at the same instant with a policy or missing cutoff_source" do
        change = period_after_boundary
        attempt(change, occurred_at: now - 10.minutes, requested_cutoff_at: requested_at, schedule_version: 1)
        lock_now = period_after_boundary(external_id: "jan-a", start_date: "2027-01-01", end_date: "2027-01-15",
          pay_date: "2027-01-29", cutoff_at: guam.local(2027, 1, 22, 17))
        attempt(lock_now, occurred_at: now - 10.minutes, requested_action: "lock_now", schedule_version: 1)
        moment = (now - 9.minutes).iso8601

        [ "policy", nil ].each_with_index do |source, index|
          version = 2 + index # each publication of a period needs its own version
          publish(change, version: version, cutoff_at: requested_at, cutoff_source: source)
          reject(change, version: version, cutoff_at: requested_at, cutoff_source: source)
          publish(lock_now, version: version, cutoff_at: moment, cutoff_source: source)
          reject(lock_now, version: version, cutoff_at: moment, cutoff_source: source)
        end
        expect(inventory.undelivered_calendar_publications_count(effective_on, now: now)).to eq(2)

        publish(change, version: 4, cutoff_at: requested_at)
        expect(inventory.undelivered_calendar_publications_count(effective_on, now: now)).to eq(1)
        reject(lock_now, version: 4, cutoff_at: moment) # an override rejection answers the lock-now
        expect(inventory.undelivered_calendar_publications_count(effective_on, now: now)).to eq(0)
      end

      it "matches a lock_now by the moment of the request and a reset by the policy cutoff" do
        lock_now = period_after_boundary
        attempt(lock_now, occurred_at: now - 10.minutes, requested_action: "lock_now", schedule_version: 1)
        publish(lock_now, version: 2, cutoff_at: (now - 3.hours).iso8601)
        expect(inventory.undelivered_calendar_publications_count(effective_on, now: now)).to eq(1)
        publish(lock_now, version: 3, cutoff_at: (now - 9.minutes).iso8601)
        expect(inventory.undelivered_calendar_publications_count(effective_on, now: now)).to eq(0)

        reset = period_after_boundary(external_id: "jan-a", start_date: "2027-01-01", end_date: "2027-01-15",
          pay_date: "2027-01-29", cutoff_at: guam.local(2027, 1, 22, 17))
        attempt(reset, occurred_at: now - 10.minutes, requested_action: "reset", schedule_version: 1)
        publish(reset, version: 2, cutoff_at: reset.default_cutoff_at.iso8601, cutoff_source: "override")
        expect(inventory.undelivered_calendar_publications_count(effective_on, now: now)).to eq(1)
        publish(reset, version: 3, cutoff_at: reset.default_cutoff_at.iso8601, cutoff_source: "policy")
        expect(inventory.undelivered_calendar_publications_count(effective_on, now: now)).to eq(0)
      end

      # Same cutoff and source as the request: only the version makes these rows invalid evidence.
      def reject_out_of_range(period)
        [ 2_147_483_648, 9_999_999_999, "999999999999999999", "99999999999999999999999", 0, -1, "abc", "" ].each do |bad|
          reject(period, version: bad, cutoff_at: requested_at, cutoff_source: "override")
        end
      end

      it "bounds schedule versions to what the publisher accepts" do
        expect(Payroll::LockControl.safe_version(1)).to eq(1)
        expect(Payroll::LockControl.safe_version(2_147_483_647)).to eq(2_147_483_647)
        [ 2_147_483_648, 9_999_999_999, 0, -1, "abc", "", nil ].each { |bad| expect(Payroll::LockControl.safe_version(bad)).to be_nil, bad.inspect }
      end

      it "never treats an out-of-range or malformed rejected schedule_version as evidence for an unconfirmed request (Inventory)" do
        period = period_after_boundary
        attempt(period, occurred_at: now - 10.minutes, requested_cutoff_at: requested_at, schedule_version: 1)
        reject_out_of_range(period)

        # No succeeded request exists, so LockControl has no pending change: the count comes from the
        # unconfirmed-request lookup alone.
        expect(Payroll::LockControl.new(period: period, now: now).state[:pending_change]).to be_nil
        expect(inventory.undelivered_calendar_publications_count(effective_on, now: now)).to eq(1)

        # Control: a valid newer version with the same cutoff and source is still evidence.
        reject(period, version: 2, cutoff_at: requested_at, cutoff_source: "override")
        expect(inventory.undelivered_calendar_publications_count(effective_on, now: now)).to eq(0)
      end

      it "never treats an out-of-range or malformed rejected schedule_version as evidence for a pending change (LockControl)" do
        period = period_after_boundary
        AuditLog.record!(action: Payroll::LockControl::REQUESTED, actor: admin, auditable: period, event_category: "payroll",
          outcome: "succeeded", occurred_at: now - 20.minutes,
          metadata: { requested_action: "change", cornerstone_schedule_version: period.schedule_version + 1,
                      cornerstone_cutoff_at: requested_at })
        reject_out_of_range(period)

        expect { Payroll::LockControl.new(period: period, now: now).state }.not_to raise_error
        expect(Payroll::LockControl.new(period: period, now: now).state.dig(:pending_change, :state)).to eq("pending")

        # Control: a valid newer version with the same cutoff and source is still evidence.
        reject(period, version: period.schedule_version + 1, cutoff_at: requested_at, cutoff_source: "override")
        expect(Payroll::LockControl.new(period: period, now: now).state.dig(:pending_change, :state)).to eq("rejected")
      end

      it "keeps a request recorded against an out-of-range schedule_version counted, without a SQL integer cast" do
        period = period_after_boundary
        attempt(period, occurred_at: now - 10.minutes, requested_cutoff_at: requested_at, schedule_version: 9_999_999_999)
        publish(period, version: 2, cutoff_at: requested_at)
        reject(period, version: 2, cutoff_at: requested_at)

        expect(inventory.undelivered_calendar_publications_count(effective_on, now: now)).to eq(1)
      end

      it "measures a publication against when the request was made, not when a deferred outcome was recorded" do
        period = period_after_boundary
        request_id = attempt(period, occurred_at: now - 10.minutes, requested_cutoff_at: requested_at, schedule_version: 1)
        # The call timed out 30 seconds later; Cornerstone's publication landed while it was still open.
        publish(period, version: 2, cutoff_at: requested_at, created_at: now - 9.minutes - 45.seconds)
        outcome(period, outcome: "deferred", occurred_at: now - 9.minutes - 30.seconds, request_id: request_id,
                        requested_cutoff_at: requested_at, schedule_version: 1)

        expect(inventory.undelivered_calendar_publications_count(effective_on, now: now)).to eq(0)
      end

      it "answers a deferred request by its own request_id and the attempt's time, whichever side of the timeout the publication lands" do
        period = period_after_boundary
        outcomes = lambda do |request_id, recorded_at|
          outcome(period, outcome: "deferred", occurred_at: recorded_at, request_id: request_id,
                          requested_cutoff_at: requested_at, schedule_version: 1)
        end

        # Landed while the call was open (before the timeout was recorded).
        first = attempt(period, occurred_at: now - 20.minutes, requested_cutoff_at: requested_at, schedule_version: 1)
        outcomes.call(first, now - 19.minutes - 30.seconds)
        expect(inventory.undelivered_calendar_publications_count(effective_on, now: now)).to eq(1)
        publish(period, version: 2, cutoff_at: requested_at, created_at: now - 19.minutes - 45.seconds)
        expect(inventory.undelivered_calendar_publications_count(effective_on, now: now)).to eq(0)

        # Landed after the timeout was recorded, for a second request on the same period.
        second = attempt(period, occurred_at: now - 10.minutes, requested_cutoff_at: (now + 5.days).iso8601, schedule_version: 2)
        outcome(period, outcome: "deferred", occurred_at: now - 9.minutes - 30.seconds, request_id: second,
                        requested_cutoff_at: (now + 5.days).iso8601, schedule_version: 2)
        expect(inventory.undelivered_calendar_publications_count(effective_on, now: now)).to eq(1)
        publish(period, version: 3, cutoff_at: (now + 5.days).iso8601, created_at: now - 9.minutes)
        expect(inventory.undelivered_calendar_publications_count(effective_on, now: now)).to eq(0)
      end

      it "does not let another request's deferred outcome borrow a different attempt's time" do
        period = period_after_boundary
        older = attempt(period, occurred_at: now - 30.minutes, requested_cutoff_at: requested_at, schedule_version: 1)
        newer = attempt(period, occurred_at: now - 5.minutes, requested_cutoff_at: requested_at, schedule_version: 1)
        outcome(period, outcome: "deferred", occurred_at: now - 4.minutes, request_id: newer,
                        requested_cutoff_at: requested_at, schedule_version: 1)
        # Published 20 minutes ago: after the older attempt, before the newer one was even made.
        publish(period, version: 2, cutoff_at: requested_at, created_at: now - 20.minutes)
        outcome(period, outcome: "failed", occurred_at: now - 29.minutes, request_id: older)

        expect(inventory.undelivered_calendar_publications_count(effective_on, now: now)).to eq(1) # the newer request is unanswered
      end

      it "stops counting an attempt whose requested time has passed" do
        period = period_after_boundary
        attempt(period, occurred_at: now - 3.hours, requested_cutoff_at: (now - 1.hour).iso8601)
        expect(inventory.undelivered_calendar_publications_count(effective_on, now: now)).to eq(0)
      end
    end

    describe "a delayed outbox worker" do
      let(:env) { { "CORNERSTONE_PAYROLL_EVENTS_URL" => "https://payroll.example.test/events", "PAYROLL_SHARED_SECRET" => shared_secret } }
      let(:sent) { [] }
      let(:client) { ->(*args) { sent << args; Struct.new(:code).new("200") } }
      let(:event) do
        PayrollOutboxEvent.create!(payroll_calendar_period: period_after_boundary, event_type: "payroll_batch.finalized",
          occurred_at: now, payload: { event_type: "payroll_batch.finalized" })
      end

      # `waited` passes between building the worker and claiming (queue, event lock);
      # `stall` passes between the persisted claim and the send.
      def dispatch(waited: 0, stall: 0)
        # construction, claim, the send-lock scope check, then the deadline check
        ticks = [ 1000.0, 1000.0 + waited, 1000.0 + waited, 1000.0 + waited + stall ].each
        dispatcher = Payroll::OutboxDispatcher.new(event_id: event.id, now: now, env: env, client: client,
                                                   monotonic_clock: -> { ticks.next })
        dispatcher.call
      end

      it "does not start the HTTP call once its persisted claim is too old to finish inside the claim window" do
        stall = Payroll::OutboxDispatcher::MAX_CLAIM_AGE_BEFORE_SEND.to_f + 1

        expect(dispatch(stall: stall)).to include(status: "claim_expired")
        expect(sent).to be_empty
        expect(event.reload).to have_attributes(delivery_status: "pending", delivery_attempts: 1, last_delivery_attempt_at: now)
        expect(event.next_delivery_attempt_at).to eq(now + Payroll::OutboxDispatcher::CLAIM_TIMEOUT)
      end

      it "sends when the claim is still young enough (control)" do
        expect(dispatch(stall: Payroll::OutboxDispatcher::MAX_CLAIM_AGE_BEFORE_SEND.to_f - 1)).to include(status: "delivered")
        expect(sent.size).to eq(1)
      end

      it "persists the instant a delayed worker actually claimed, and measures the send deadline from that instant" do
        waited = 300.0 # five minutes between building the worker and winning the event lock

        expect(dispatch(waited: waited, stall: 1)).to include(status: "delivered")
        expect(event.reload.last_delivery_attempt_at).to eq(now + waited)
        expect(sent.size).to eq(1)

        # A worker this late AND stalled after claiming still cannot send past the window.
        stalled_event = PayrollOutboxEvent.create!(payroll_calendar_period: event.payroll_calendar_period, event_type: "payroll_batch.finalized",
          occurred_at: now, payload: { event_type: "payroll_batch.finalized" })
        ticks = [ 1000.0, 1300.0, 1300.0, 1300.0 + Payroll::OutboxDispatcher::MAX_CLAIM_AGE_BEFORE_SEND.to_f + 1 ].each
        result = Payroll::OutboxDispatcher.new(event_id: stalled_event.id, now: now, env: env, client: client,
                                               monotonic_clock: -> { ticks.next }).call
        expect(result).to include(status: "claim_expired")
        expect(sent.size).to eq(1)
      end

      it "records the claim the inventory relies on before the send is recorded" do
        allow_any_instance_of(Payroll::OutboxDispatcher).to receive(:record_delivery!).and_wrap_original do |record, *args|
          expect(inventory_sends_outstanding).to eq(1) # claimed, not yet recorded: activation must see it
          record.call(*args)
        end

        dispatch
      end

      def inventory_sends_outstanding
        Payroll::PeriodOwnershipFence::Inventory.outbox_sends_possibly_outstanding_count(effective_on, now: now)
      end

      describe "the durable send ledger" do
        def ledger_dispatch(client)
          Payroll::OutboxDispatcher.new(event_id: event.id, now: now, env: env, client: client).call
        end

        def later_count
          inventory_sends = Payroll::PeriodOwnershipFence::Inventory
          inventory_sends.outbox_sends_possibly_outstanding_count(effective_on, now: now + 10.minutes)
        end

        def actions
          AuditLog.where(auditable: event, action: [ Payroll::OutboxDispatcher::SEND_STARTED, Payroll::OutboxDispatcher::SEND_RESOLVED ])
                  .order(:id).pluck(:action).map { |action| action.split(".").last }
        end

        it "records the start before the call and keeps an ambiguous failure unresolved long after the claim window" do
          { Net::ReadTimeout => "read timeout", Errno::ECONNRESET => "reset", EOFError => "eof" }.each_key do |error|
            PayrollOutboxEvent.where(id: event.id).update_all(delivery_status: "pending", next_delivery_attempt_at: nil)
            result = ledger_dispatch(->(*_args) { raise error })
            expect(result).to include(status: "failed")
            expect(later_count).to eq(1), error.name
          end
          # Each attempt records that it ended, but ambiguously: that does not clear it while the event is undelivered.
          expect(actions).to eq(%w[send_started send_resolved] * 3)
          expect(resolutions).to eq(%w[ambiguous] * 3)
        end

        def resolutions
          AuditLog.where(auditable: event, action: Payroll::OutboxDispatcher::SEND_RESOLVED).order(:id).map { |row| row.metadata["resolution"] }
        end

        it "resolves its own attempt as delivered when the send succeeds" do
          expect(ledger_dispatch(client)).to include(status: "delivered")
          expect(actions).to eq(%w[send_started send_resolved])
          expect(resolutions).to eq(%w[delivered])
          expect(later_count).to eq(0)
        end

        it "treats an old resolution row with no resolution as definitive (rows written before resolutions were recorded)" do
          ledger = { actor: nil, actor_kind: "system", source: "system", event_category: "integration", auditable: event }
          AuditLog.record!(action: Payroll::OutboxDispatcher::SEND_STARTED, metadata: { event_id: event.event_id, attempt: 1 }, **ledger)
          expect(later_count).to eq(1)

          AuditLog.record!(action: Payroll::OutboxDispatcher::SEND_RESOLVED, metadata: { event_id: event.event_id, attempt: 1 }, **ledger)
          expect(later_count).to eq(0)
        end

        it "records a 5xx as unresolved but resolves a 4xx refusal and failures before the request left" do
          expect(ledger_dispatch(->(*_args) { Struct.new(:code).new("503") })).to include(status: "failed")
          expect(later_count).to eq(1)

          PayrollOutboxEvent.where(id: event.id).update_all(delivery_status: "pending", next_delivery_attempt_at: nil)
          AuditLog.where(auditable: event).count # (started rows stay; a resolved row only matches its own attempt)
          expect(ledger_dispatch(->(*_args) { Struct.new(:code).new("422") })).to include(status: "failed")
          expect(later_count).to eq(1) # attempt 1 (the 503) is still unresolved: a later refusal does not clear it
          expect(resolutions).to eq(%w[ambiguous refused])
        end

        describe "operator reconciliation" do
          let(:reconciliation) { Payroll::OutboxSendReconciliation }

          def reconcile!(attempt: 1, actor: admin, reason: "Cornerstone has no receipt for this event; worker host was replaced",
                         at: Time.current + 1.hour, target: event, native_effective_on: effective_on)
            reconciliation.reconcile!(event_id: target.event_id, attempt: attempt, actor: actor, reason: reason,
                                      native_effective_on: native_effective_on, now: at)
          end

          before do
            # Repeated definitive refusals after an ambiguous attempt: nothing will ever deliver the event.
            ledger_dispatch(->(*_args) { Struct.new(:code).new("503") })
            PayrollOutboxEvent.where(id: event.id).update_all(delivery_status: "pending", next_delivery_attempt_at: nil)
            ledger_dispatch(->(*_args) { Struct.new(:code).new("422") })
          end

          it "lists the blocking attempt and clears it only through an audited, reasoned operator step" do
            expect(later_count).to eq(1)
            expect(reconciliation.outstanding(native_effective_on: effective_on))
              .to contain_exactly(hash_including(event_id: event.event_id, attempt: 1, prior_resolution: "ambiguous", delivery_status: "failed"))

            entry = reconcile!
            expect(entry).to have_attributes(action: Payroll::OutboxDispatcher::SEND_RESOLVED, user_id: admin.id, actor_kind: "user", source: "admin")
            expect(entry.metadata).to include("attempt" => 1, "resolution" => "reconciled", "prior_resolution" => "ambiguous",
                                              "native_effective_on" => effective_on.iso8601,
                                              "reason" => a_string_including("no receipt"))
            expect(later_count).to eq(0)
            expect(reconciliation.outstanding(native_effective_on: effective_on)).to be_empty

            expect { reconcile! }.to raise_error(Payroll::OutboxSendReconciliation::Error, /no unresolved send_started/)
          end

          it "refuses without a reason, a payroll administrator, a real attempt, or enough age" do
            error = Payroll::OutboxSendReconciliation::Error
            expect { reconcile!(reason: "  ") }.to raise_error(error, /reason is required/)
            expect { reconcile!(actor: employee) }.to raise_error(error, /payroll administrator/)
            expect { reconcile!(actor: nil) }.to raise_error(error, /payroll administrator/)
            expect { reconcile!(attempt: "one") }.to raise_error(error, /positive whole number/)
            expect { reconcile!(attempt: 2) }.to raise_error(error, /no unresolved send_started/) # the 422 resolved itself
            expect { reconcile!(attempt: 9) }.to raise_error(error, /no unresolved send_started/)
            expect { reconcile!(at: Time.current + 1.minute) }.to raise_error(error, /may still be sending/)
            expect { reconcile!(native_effective_on: nil) }.to raise_error(error, /native_effective_on must be an ISO date/)
            expect { reconcile!(native_effective_on: "2026-13-01") }.to raise_error(error, /native_effective_on must be an ISO date/)
            expect(later_count).to eq(1)
          end

          it "refuses a pre-boundary attempt and appends no audit row" do
            pre_boundary = period_after_boundary(external_id: "dec-a", start_date: "2026-12-01", end_date: "2026-12-15",
              pay_date: "2026-12-31", cutoff_at: guam.local(2026, 12, 24, 17))
            pre_event = PayrollOutboxEvent.create!(payroll_calendar_period: pre_boundary, event_type: "payroll_batch.finalized",
              occurred_at: now, payload: { event_type: "payroll_batch.finalized" })
            # An unresolved attempt on a period that ends before the boundary (activation never counts it).
            AuditLog.record!(action: Payroll::OutboxDispatcher::SEND_STARTED, actor: nil, actor_kind: "system", source: "system",
              event_category: "integration", auditable: pre_event, occurred_at: Time.current - 1.hour,
              metadata: { event_id: pre_event.event_id, attempt: 1 })
            error = Payroll::OutboxSendReconciliation::Error

            audit_rows = AuditLog.count
            expect { reconcile!(target: pre_event) }.to raise_error(error, /on or after #{effective_on.iso8601}/)
            # The same rule against the boundary: an event whose period ends before a later effective date is refused too.
            expect { reconcile!(native_effective_on: Date.new(2027, 1, 1)) }.to raise_error(error, /on or after 2027-01-01/)
            expect(AuditLog.count).to eq(audit_rows)
            expect(later_count).to eq(1)
          end

          it "refuses while a worker holds the send lock" do
            # A separate session: transactional examples share one connection across threads.
            worker = separate_pg_session
            worker.exec("SELECT pg_advisory_lock_shared(#{described_class::SEND_LOCK_KEY})")

            expect { reconcile! }.to raise_error(Payroll::OutboxSendReconciliation::Error, /send is in progress/)
            expect(later_count).to eq(1)
          ensure
            worker&.close
          end
        end

        it "resolves an attempt that failed definitively and has nothing earlier outstanding" do
          [ Errno::ECONNREFUSED, SocketError, Net::OpenTimeout ].each do |error|
            fresh = PayrollOutboxEvent.create!(payroll_calendar_period: event.payroll_calendar_period, event_type: "payroll_batch.finalized",
              occurred_at: now, payload: { event_type: "payroll_batch.finalized" })
            Payroll::OutboxDispatcher.new(event_id: fresh.id, now: now, env: env, client: ->(*_args) { raise error }).call
            ledger = AuditLog.where(auditable: fresh).order(:id).pluck(:action).map { |action| action.split(".").last }
            expect(ledger).to eq(%w[send_started send_resolved]), error.name
          end
          expect(later_count).to eq(0)
        end

        it "is cleared once a later attempt delivers the event" do
          ledger_dispatch(->(*_args) { raise Net::ReadTimeout })
          expect(later_count).to eq(1)

          PayrollOutboxEvent.where(id: event.id).update_all(next_delivery_attempt_at: nil)
          expect(ledger_dispatch(client)).to include(status: "delivered")
          expect(later_count).to eq(0)
        end
      end

      describe "send lock hygiene" do
        let(:connection) { ActiveRecord::Base.connection }

        before { allow(connection).to receive(:select_value).and_call_original }

        # These examples stub the unlock, so drop any session lock the real connection still holds.
        after { connection.raw_connection.exec("SELECT pg_advisory_unlock_all()") }

        it "discards the connection when the unlock cannot be confirmed" do
          allow(connection).to receive(:select_value).with(/pg_advisory_unlock_shared/).and_return(false)
          expect(connection).to receive(:disconnect!)

          expect(dispatch).to include(status: "delivered")
        end

        it "discards the connection when the unlock itself fails, keeping the send's own result" do
          allow(connection).to receive(:select_value).with(/pg_advisory_unlock_shared/).and_raise(ActiveRecord::StatementInvalid, "gone")
          expect(connection).to receive(:disconnect!)

          expect(dispatch).to include(status: "delivered")
        end

        it "still releases and discards when taking the lock fails, and sends nothing" do
          allow(connection).to receive(:select_value).with(/pg_advisory_lock_shared/).and_raise(ActiveRecord::StatementInvalid, "cancelled")
          allow(connection).to receive(:select_value).with(/pg_advisory_unlock_shared/).and_return(false)
          expect(connection).to receive(:disconnect!)

          expect(dispatch).to include(status: "failed")
          expect(sent).to be_empty
        end

        it "leaves a connection that released its lock alone" do
          expect(connection).not_to receive(:disconnect!)

          expect(dispatch).to include(status: "delivered")
        end
      end

      it "leaves the send budget inside the claim window the inventory relies on" do
        expect(Payroll::OutboxDispatcher::MAX_CLAIM_AGE_BEFORE_SEND + Payroll::OutboxDispatcher::SEND_BUDGET)
          .to eq(Payroll::OutboxDispatcher::CLAIM_TIMEOUT)
      end
    end

    describe "outbox sends that may still be in flight" do
      def outbox_event(period, last_attempt_at:)
        PayrollOutboxEvent.create!(payroll_calendar_period: period, event_type: "payroll_batch.finalized", occurred_at: now,
          payload: {}, delivery_status: "pending", delivery_attempts: 1, last_delivery_attempt_at: last_attempt_at,
          next_delivery_attempt_at: last_attempt_at + Payroll::OutboxDispatcher::CLAIM_TIMEOUT)
      end

      def activate_accounting
        transitions.activate(request_id: SecureRandom.uuid, reason: "Account for pending work",
          external_fence_request: fence_request, account_for_in_flight: true)
      end

      it "refuses activation with 409 post_boundary_delivery_in_flight while a post-boundary claim may still send" do
        outbox_event(period_after_boundary, last_attempt_at: now - 10.seconds)

        expect { activate_accounting }.to raise_error(Payroll::PeriodOwnershipFence::Error) do |error|
          expect([ error.code, error.status ]).to eq([ "post_boundary_delivery_in_flight", :conflict ])
          expect(error.details[:outstanding_sends]).to eq(1)
        end
        expect(PayrollPeriodOwnershipFence.count).to eq(0)
        expect(PayrollPeriodOwnershipFenceEvent.last.refusal_code).to eq("post_boundary_delivery_in_flight")
      end

      it "accounts for the pending event once its claim window has passed" do
        outbox_event(period_after_boundary, last_attempt_at: now - 5.minutes)

        result = activate_accounting
        expect(result.verification["in_flight"]["in_flight_imports"]).to eq("observed" => 1, "accounted" => 1)
      end

      it "leaves a pre-boundary delivery in flight alone" do
        pre_boundary = period_after_boundary(external_id: "dec-a", start_date: "2026-12-01", end_date: "2026-12-15",
          pay_date: "2026-12-31", cutoff_at: guam.local(2026, 12, 24, 17))
        outbox_event(pre_boundary, last_attempt_at: now - 10.seconds)

        expect(activate_accounting.fence.state).to eq("fenced")
      end
    end
  end

  describe "presenter snapshots" do
    it "reads inside one REPEATABLE READ transaction unless the caller already holds one" do
      allow(ActiveRecord::Base.connection).to receive(:transaction_open?).and_return(false)
      expect(ActiveRecord::Base).to receive(:transaction).with(isolation: :repeatable_read).and_yield

      expect(Payroll::PeriodOwnershipFence::Presenter.show).to include(configured: false)
    end

    it "renders a supplied transition fence instead of re-reading the singleton row" do
      activated = transitions.activate(request_id: SecureRandom.uuid, reason: "Activate", external_fence_request: fence_request)
      transitions(at: now + 2.hours).release(request_id: SecureRandom.uuid, reason: "Release", external_release: signed_release)

      expect(PayrollPeriodOwnershipFence.sole.state).to eq("legacy_open")
      shown = Payroll::PeriodOwnershipFence::Presenter.show(fence: activated.fence)
      expect(shown.dig(:fence, :state)).to eq("fenced")
    end
  end

  describe "cutoff-change request lifecycle versus activation" do
    # Class-level so each thread gets its own connection; data is committed and cleaned up below.
    self.use_transactional_tests = false

    let(:lifecycle_external_id) { "6c6f636b-0000-4000-8000-0000000000a1" } # the real client only accepts a UUID
    let(:jan_effective_on) { Date.new(2027, 1, 1) }
    let(:requested_cutoff) { guam.local(2027, 1, 20, 17) }
    let!(:period) do
      create(:payroll_calendar_period, external_pay_period_id: lifecycle_external_id, start_date: "2027-01-01", end_date: "2027-01-15",
        pay_date: "2027-01-29", cutoff_at: guam.local(2027, 1, 22, 17), lock_mode: "scheduled", cutoff_enforcement_starts_on: "2026-10-16")
    end

    around do |example|
      example.run
    ensure
      ActiveRecord::Base.transaction do
        conn = ActiveRecord::Base.connection
        conn.execute("DROP TRIGGER IF EXISTS payroll_period_ownership_fence_events_append_only ON payroll_period_ownership_fence_events")
        conn.execute("DROP TRIGGER IF EXISTS payroll_period_ownership_fences_lifecycle ON payroll_period_ownership_fences")
        conn.execute("DELETE FROM payroll_period_ownership_fence_events")
        conn.execute("DELETE FROM payroll_period_ownership_fences")
        conn.execute(PayrollPeriodOwnershipFenceGuards.schema_sql)
        conn.execute("ALTER TABLE audit_logs DISABLE TRIGGER audit_logs_append_only")
        AuditLog.where(auditable_type: [ "PayrollPeriodOwnershipFenceEvent", "PayrollCalendarPeriod", "PayrollOutboxEvent" ]).delete_all
        conn.execute("ALTER TABLE audit_logs ENABLE TRIGGER audit_logs_append_only")
        conn.execute("ALTER TABLE payroll_outbox_events DISABLE TRIGGER payroll_outbox_events_payload_immutable")
        PayrollOutboxEvent.where(payroll_calendar_period_id: PayrollCalendarPeriod.where(external_pay_period_id: [ lifecycle_external_id, "ended-dec" ]).select(:id)).delete_all
        conn.execute("ALTER TABLE payroll_outbox_events ENABLE TRIGGER payroll_outbox_events_payload_immutable")
        conn.execute("ALTER TABLE payroll_calendar_periods DISABLE TRIGGER payroll_calendar_periods_cutoff_guard")
        conn.execute("ALTER TABLE payroll_calendar_period_revisions DISABLE TRIGGER payroll_calendar_period_revisions_append_only")
        PayrollCalendarPeriodRevision.where(payroll_calendar_period_id: period.id).delete_all
        conn.execute("ALTER TABLE payroll_calendar_period_revisions ENABLE TRIGGER payroll_calendar_period_revisions_append_only")
        PayrollCalendarPeriod.where(external_pay_period_id: [ lifecycle_external_id, "ended-dec" ]).delete_all
        conn.execute("ALTER TABLE payroll_calendar_periods ENABLE TRIGGER payroll_calendar_periods_cutoff_guard")
        User.where(id: admin.id).delete_all
      end
    end

    def request_change!
      Payroll::LockControl.new(period: PayrollCalendarPeriod.find(period.id), now: now).request!(
        user: admin, action: "change", reason: "Move the lock", publication_id: period.publication_id,
        request_id: SecureRandom.uuid, cutoff_at: requested_cutoff.iso8601
      )
    end

    def activate_jan!(account: false)
      transitions.activate(request_id: SecureRandom.uuid, reason: "Activate from Jan 1", account_for_in_flight: account,
        external_fence_request: fence_request("native_effective_on" => jan_effective_on.iso8601))
    end

    it "refuses activation while a request is in flight, then proceeds once its outcome is recorded" do
      entered = Queue.new
      release = Queue.new
      client = Object.new
      client.define_singleton_method(:request_change) do |**|
        entered << :in_flight
        release.pop(timeout: 10)
        raise Payroll::CutoffChangeClient::Rejected.new("Cornerstone refused", status: 422)
      end
      allow(Payroll::CutoffChangeClient).to receive(:new).and_return(client)
      requester = nil

      begin
        requester = Thread.new do
          ActiveRecord::Base.connection_pool.with_connection { request_change! }
        rescue StandardError => e
          e
        end
        expect(entered.pop(timeout: 10)).to eq(:in_flight)

        expect(Payroll::PeriodOwnershipFence::Inventory.undelivered_calendar_publications_count(jan_effective_on, now: now)).to eq(1)
        expect { activate_jan! }.to raise_error(Payroll::PeriodOwnershipFence::Error) do |error|
          expect(error.code).to eq("external_in_flight_unaccounted")
          expect(error.details[:unaccounted_categories]).to include("undelivered_calendar_publications")
          expect(error.details.dig(:in_flight, "undelivered_calendar_publications")).to eq("observed" => 1, "accounted" => 0)
        end
        expect(PayrollPeriodOwnershipFence.count).to eq(0)

        release << :answer
        expect(requester.value).to be_a(Payroll::CutoffChangeClient::Rejected)
      ensure
        release << :answer
        requester&.join(10) || requester&.kill
        requester&.join(2)
      end

      result = activate_jan!(account: true)
      expect(result.verification["in_flight"]["undelivered_calendar_publications"]).to eq("observed" => 0, "accounted" => 0)
      expect(result.fence.state).to eq("fenced")
    end

    describe "a request that fails" do
      def fail_with(error)
        client = instance_double(Payroll::CutoffChangeClient)
        allow(Payroll::CutoffChangeClient).to receive(:new).and_return(client)
        allow(client).to receive(:request_change).and_raise(error)
        expect { request_change! }.to raise_error(error.class)
      end

      def undelivered
        Payroll::PeriodOwnershipFence::Inventory.undelivered_calendar_publications_count(jan_effective_on, now: now)
      end

      it "stays counted after an uncertain transport failure, and a matching publication then clears it" do
        fail_with(Payroll::CutoffChangeClient::Unavailable.new("Cornerstone lock-time request failed (Errno::ECONNRESET)"))

        expect(AuditLog.where(action: Payroll::LockControl::REQUESTED, auditable: period).sole.metadata).to include("delivery_uncertain" => true)
        expect(undelivered).to eq(1)

        PayrollCalendarPeriodRevision.create!(payroll_calendar_period: period, schedule_version: period.schedule_version + 1,
          publication_id: SecureRandom.uuid, request_checksum: Digest::SHA256.hexdigest("answer"), published_at: Time.current,
          payload: { "cutoff_at" => requested_cutoff.iso8601, "cutoff_source" => "override" })
        expect(undelivered).to eq(0)
      end

      it "is cleared at once by Cornerstone's own refusal" do
        fail_with(Payroll::CutoffChangeClient::Rejected.new("The new time is too close to payday", status: 422))

        expect(AuditLog.where(action: Payroll::LockControl::REQUESTED, auditable: period).sole.metadata).not_to have_key("delivery_uncertain")
        expect(undelivered).to eq(0)
      end

      it "is cleared at once by a failure before anything was sent" do
        fail_with(Payroll::CutoffChangeClient::NotSent.new("CORNERSTONE_PAYROLL_EVENTS_URL is not configured"))

        expect(AuditLog.where(action: Payroll::LockControl::REQUESTED, auditable: period).sole.metadata).not_to have_key("delivery_uncertain")
        expect(undelivered).to eq(0)
      end

      # The real client, with only the HTTP transport injected, so its own classification is what runs.
      {
        Errno::ECONNREFUSED => 0, Errno::EHOSTUNREACH => 0, Errno::ENETUNREACH => 0, SocketError => 0,
        Net::OpenTimeout => 0, Resolv::ResolvError => 0,
        Errno::ECONNRESET => 1, EOFError => 1, Net::ReadTimeout => 1, Net::WriteTimeout => 1
      }.each do |transport_error, counted|
        it "counts #{counted} undelivered request(s) after the real client sees #{transport_error}" do
          http = ->(*_args) { raise transport_error }
          allow(Payroll::CutoffChangeClient).to receive(:new)
            .and_return(Payroll::CutoffChangeClient.new(env: { "CORNERSTONE_PAYROLL_EVENTS_URL" => "https://payroll.example.test/events",
                                                               "PAYROLL_SHARED_SECRET" => shared_secret }, http: http))

          expect { request_change! }.to raise_error(Payroll::CutoffChangeClient::Error)
          expect(undelivered).to eq(counted)
        end
      end

      it "stays counted after a 5xx or dropped connection, which may have been applied" do
        fail_with(Payroll::CutoffChangeClient::Unavailable.new("Cornerstone returned HTTP 502"))

        expect(undelivered).to eq(1)
      end
    end

    describe "an outbox send in progress" do
      let(:env) { { "CORNERSTONE_PAYROLL_EVENTS_URL" => "https://payroll.example.test/events", "PAYROLL_SHARED_SECRET" => shared_secret } }
      let(:sent) { Queue.new }
      let(:event) do
        PayrollOutboxEvent.create!(payroll_calendar_period: period, event_type: "payroll_batch.finalized", occurred_at: now,
          payload: { event_type: "payroll_batch.finalized" })
      end

      def run_worker(dispatcher, results, query_cache: false)
        Thread.new do
          ActiveRecord::Base.connection_pool.with_connection do
            results << (query_cache ? ActiveRecord::Base.cache { dispatcher.call } : dispatcher.call)
          end
        rescue StandardError => e
          results << e
        end
      end

      def stop(*threads)
        threads.compact.each { |thread| thread.join(10) || thread.kill }
        threads.compact.each { |thread| thread.join(2) }
      end

      it "makes activation refuse with 409 post_boundary_delivery_in_flight for as long as the HTTP call is open, even past the claim window" do
        in_call = Queue.new
        finish = Queue.new
        results = Queue.new
        client = lambda do |*_args|
          in_call << :sending
          finish.pop(timeout: 10)
          sent << :request
          Struct.new(:code).new("200")
        end
        # The claim is ten minutes old: the claim-window guard no longer covers it, only the send lock does.
        worker = run_worker(Payroll::OutboxDispatcher.new(event_id: event.id, now: now - 10.minutes, env: env, client: client), results)

        begin
          expect(in_call.pop(timeout: 10)).to eq(:sending)
          # The lock itself, independent of the durable record and the claim window: it cannot be taken while the call is open.
          ActiveRecord::Base.transaction { expect(described_class.try_exclusive_send_lock!).to be(false) }

          expect { activate_jan!(account: true) }.to raise_error(Payroll::PeriodOwnershipFence::Error) do |error|
            expect([ error.code, error.status ]).to eq([ "post_boundary_delivery_in_flight", :conflict ])
          end
          expect(PayrollPeriodOwnershipFence.count).to eq(0)

          finish << :done
          expect(results.pop(timeout: 10)).to include(status: "delivered")
        ensure
          finish << :done
          stop(worker)
        end

        expect(activate_jan!(account: true).fence.state).to eq("fenced") # the lock is released with the call
      end

      it "keeps refusing after the worker's database session is lost and the claim window has passed, until a retry delivers" do
        in_call = Queue.new
        finish = Queue.new
        results = Queue.new
        worker_pid = nil
        client = lambda do |*_args|
          worker_pid = ActiveRecord::Base.connection.select_value("SELECT pg_backend_pid()")
          in_call << :sending
          finish.pop(timeout: 10)
          sent << :request
          Struct.new(:code).new("200")
        end
        worker = run_worker(Payroll::OutboxDispatcher.new(event_id: event.id, now: now - 10.minutes, env: env, client: client), results)

        begin
          expect(in_call.pop(timeout: 10)).to eq(:sending)
          ActiveRecord::Base.connection.select_value("SELECT pg_terminate_backend(#{worker_pid})") # failover / restart / disconnect
          expect(wait_until { send_lock_holders.zero? }).to be(true) # PostgreSQL dropped the advisory lock with the session

          expect { activate_jan!(account: true) }.to raise_error(Payroll::PeriodOwnershipFence::Error) do |error|
            expect([ error.code, error.status ]).to eq([ "post_boundary_delivery_in_flight", :conflict ])
            expect(error.details[:outstanding_sends]).to eq(1) # the durable SEND_STARTED record, not the lock or the claim window
          end
          expect(PayrollPeriodOwnershipFence.count).to eq(0)
        ensure
          finish << :done
          stop(worker)
        end

        # Reconcile: a retry delivers the event (idempotent at Cornerstone), which ends the unresolved send.
        PayrollOutboxEvent.where(id: event.id, delivery_status: %w[pending failed]).update_all(next_delivery_attempt_at: nil)
        retry_client = ->(*_args) { Struct.new(:code).new("200") }
        Payroll::OutboxDispatcher.new(event_id: event.id, now: now, env: env, client: retry_client).call
        expect(event.reload.delivery_status).to eq("delivered")
        expect(activate_jan!(account: true).fence.state).to eq("fenced")
      end

      def ledger_actions
        AuditLog.where(auditable: event, action: [ Payroll::OutboxDispatcher::SEND_STARTED, Payroll::OutboxDispatcher::SEND_RESOLVED ])
                .order(:id).map { |row| [ row.action.split(".").last, row.metadata["resolution"] ].compact.join(":") }
      end

      it "writes no SEND_STARTED and sends nothing when its session is replaced between the send lock and the ledger write" do
        paused = Queue.new
        resume = Queue.new
        results = Queue.new
        pids = {}
        client = ->(*_args) { sent << :request; Struct.new(:code).new("200") }
        dispatcher = Payroll::OutboxDispatcher.new(event_id: event.id, now: now - 10.minutes, env: env, client: client)
        allow(dispatcher).to receive(:record_send_started!).and_wrap_original do |original, *args|
          connection = ActiveRecord::Base.connection
          pids[:locked] = connection.select_value("SELECT pg_backend_pid()")
          # What Rails does silently when a retryable statement (BEGIN, some reads) finds the session gone.
          connection.reconnect!
          pids[:current] = connection.select_value("SELECT pg_backend_pid()")
          paused << :paused
          resume.pop(timeout: 10)
          original.call(*args)
        end
        worker = run_worker(dispatcher, results)

        begin
          expect(paused.pop(timeout: 10)).to eq(:paused)
          expect(pids[:current]).not_to eq(pids[:locked])
          expect(wait_until { send_lock_holders.zero? }).to be(true) # the old session took the lock with it
          # Claimed ten minutes ago, no lock held, nothing in the ledger: activation commits.
          expect(activate_jan!(account: true).fence.state).to eq("fenced")

          resume << :go
          expect(results.pop(timeout: 10)).to include(status: "failed", error: a_string_including("send lock"))
        ensure
          resume << :go
          stop(worker)
        end

        expect(sent.size).to eq(0)
        expect(ledger_actions).to be_empty # the insert rolled back: it ran on a session without the lock
        expect(event.reload).to have_attributes(delivery_status: "failed", delivered_at: nil)
      end

      it "does not call the client, and resolves its attempt as not sent, when its session is replaced after the ledger write" do
        results = Queue.new
        client = ->(*_args) { sent << :request; Struct.new(:code).new("200") }
        dispatcher = Payroll::OutboxDispatcher.new(event_id: event.id, now: now - 10.minutes, env: env, client: client)
        allow(dispatcher).to receive(:record_send_started!).and_wrap_original do |original, *args|
          original.call(*args).tap { ActiveRecord::Base.connection.reconnect! }
        end
        worker = run_worker(dispatcher, results, query_cache: true)

        begin
          expect(results.pop(timeout: 10)).to include(status: "failed", error: a_string_including("send lock"))
        ensure
          stop(worker)
        end

        expect(sent.size).to eq(0)
        expect(ledger_actions).to eq(%w[send_started send_resolved:not_sent])
        expect(Payroll::PeriodOwnershipFence::Inventory.outbox_sends_possibly_outstanding_count(jan_effective_on, now: now + 10.minutes)).to eq(0)
      end

      it "checks the lock against PostgreSQL, not the query cache, before the HTTP call" do
        results = Queue.new
        lock_checks = Queue.new
        client = ->(*_args) { sent << :request; Struct.new(:code).new("200") }
        dispatcher = Payroll::OutboxDispatcher.new(event_id: event.id, now: now - 10.minutes, env: env, client: client)
        allow(dispatcher).to receive(:record_send_started!).and_wrap_original do |original, *args|
          original.call(*args).tap do
            # The lock is lost while the session stays the same, so only a fresh read of pg_locks can tell.
            connection = ActiveRecord::Base.connection
            connection.uncached { connection.select_value("SELECT pg_advisory_unlock_shared(#{described_class::SEND_LOCK_KEY})") }
          end
        end
        subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") do |*, payload|
          lock_checks << payload.fetch(:cached, false) if payload[:sql].to_s.include?("FROM pg_locks")
        end
        worker = run_worker(dispatcher, results, query_cache: true)

        begin
          expect(results.pop(timeout: 10)).to include(status: "failed", error: a_string_including("send lock"))
        ensure
          ActiveSupport::Notifications.unsubscribe(subscriber)
          stop(worker)
        end

        checks = Array.new(lock_checks.size) { lock_checks.pop }
        expect(checks).to eq([ false, false ]) # both ownership checks reached PostgreSQL
        expect(sent.size).to eq(0)
        expect(ledger_actions).to eq(%w[send_started send_resolved:not_sent])
      end

      it "keeps refusing while an earlier attempt may still send, even after a retry delivers the event, until that attempt resolves" do
        in_call = Queue.new
        finish = Queue.new
        results = Queue.new
        worker_pid = nil
        client_a = lambda do |*_args|
          worker_pid = ActiveRecord::Base.connection.select_value("SELECT pg_backend_pid()")
          in_call << :sending
          finish.pop(timeout: 10)
          sent << :a
          Struct.new(:code).new("200")
        end
        worker_a = run_worker(Payroll::OutboxDispatcher.new(event_id: event.id, now: now - 10.minutes, env: env, client: client_a), results)

        begin
          expect(in_call.pop(timeout: 10)).to eq(:sending)
          # A's session dies mid-call, so its lock is gone, but A itself is still running.
          ActiveRecord::Base.connection.select_value("SELECT pg_terminate_backend(#{worker_pid})")
          expect(wait_until { send_lock_holders.zero? }).to be(true)

          # A's claim has expired, so retry B claims and delivers the same event.
          client_b = ->(*_args) { sent << :b; Struct.new(:code).new("200") }
          expect(Payroll::OutboxDispatcher.new(event_id: event.id, now: now, env: env, client: client_b).call).to include(status: "delivered")
          expect(event.reload.delivery_status).to eq("delivered")
          expect(ledger_actions).to eq(%w[send_started send_started send_resolved:delivered])

          expect { activate_jan!(account: true) }.to raise_error(Payroll::PeriodOwnershipFence::Error) do |error|
            expect([ error.code, error.status ]).to eq([ "post_boundary_delivery_in_flight", :conflict ])
            expect(error.details[:outstanding_sends]).to eq(1) # A's attempt, though the event is delivered
            expect(error.message).to include("new request_id")
          end
          expect(PayrollPeriodOwnershipFence.count).to eq(0)

          finish << :done
          expect(results.pop(timeout: 10)).to include(status: "delivered")
        ensure
          finish << :done
          stop(worker_a)
        end

        expect(ledger_actions).to eq(%w[send_started send_started send_resolved:delivered send_resolved:delivered])
        expect(activate_jan!(account: true).fence.state).to eq("fenced")
      end

      def send_lock_holders
        ActiveRecord::Base.connection.select_value(<<~SQL.squish).to_i
          SELECT COUNT(*) FROM pg_locks
          WHERE locktype = 'advisory' AND granted AND mode = 'ShareLock'
            AND classid = 0 AND objid = #{described_class::SEND_LOCK_KEY}
        SQL
      end

      it "sees a send recorded just before activation takes the send lock, even when that worker's session is lost" do
        claimed = Queue.new
        resume = Queue.new
        in_call = Queue.new
        finish = Queue.new
        results = Queue.new
        worker_pid = nil
        client = lambda do |*_args|
          worker_pid = ActiveRecord::Base.connection.select_value("SELECT pg_backend_pid()")
          in_call << :sending
          finish.pop(timeout: 10)
          Struct.new(:code).new("200")
        end
        # Claimed ten minutes ago (outside the claim window), then paused: it holds neither lock yet, so
        # nothing but its own progress can show activation that a send is coming. (A worker that has not
        # claimed yet cannot get past the fence lock activation holds, so it is the paused one that matters.)
        dispatcher = Payroll::OutboxDispatcher.new(event_id: event.id, now: now - 10.minutes, env: env, client: client)
        allow(dispatcher).to receive(:claim_event!).and_wrap_original do |claim|
          claim.call.tap do
            claimed << :claimed
            resume.pop(timeout: 10)
          end
        end
        worker = run_worker(dispatcher, results)
        expect(claimed.pop(timeout: 10)).to eq(:claimed)

        # Activation is under way and has not yet taken the send lock. The worker now takes the shared lock,
        # sees no fence, commits SEND_STARTED, and loses its session as activation reaches the lock. The lock is
        # then free, so only a ledger read made AFTER taking it can still see the send.
        allow(Payroll::PeriodOwnershipFence).to receive(:try_exclusive_send_lock!).and_wrap_original do |original|
          resume << :go
          expect(in_call.pop(timeout: 10)).to eq(:sending)
          ActiveRecord::Base.connection.select_value("SELECT pg_terminate_backend(#{worker_pid})")
          expect(wait_until { send_lock_holders.zero? }).to be(true)
          original.call
        end

        begin
          expect { activate_jan!(account: true) }.to raise_error(Payroll::PeriodOwnershipFence::Error) do |error|
            expect([ error.code, error.status ]).to eq([ "post_boundary_delivery_in_flight", :conflict ])
            expect(error.details[:outstanding_sends]).to eq(1)
          end
          expect(PayrollPeriodOwnershipFence.count).to eq(0)
        ensure
          resume << :go
          finish << :done
          stop(worker)
        end
      end

      it "stops a worker that was paused after its claim from sending once activation has committed" do
        claimed = Queue.new
        resume = Queue.new
        results = Queue.new
        client = ->(*_args) { sent << :request; Struct.new(:code).new("200") }
        dispatcher = Payroll::OutboxDispatcher.new(event_id: event.id, now: now - 10.minutes, env: env, client: client)
        allow(dispatcher).to receive(:claim_event!).and_wrap_original do |claim|
          claim.call.tap do
            claimed << :claimed
            resume.pop(timeout: 10)
          end
        end
        worker = run_worker(dispatcher, results)

        begin
          expect(claimed.pop(timeout: 10)).to eq(:claimed)
          # Claimed ten minutes ago and not sending yet: nothing holds the send lock, so activation commits.
          expect(activate_jan!(account: true).fence.state).to eq("fenced")

          resume << :go
          expect(results.pop(timeout: 10)).to include(status: "fenced", code: "period_owned_by_native_timekeeping")
        ensure
          resume << :go
          stop(worker)
        end

        expect(sent.size).to eq(0)
        expect(event.reload).to have_attributes(delivery_status: "pending", delivered_at: nil)
      end

      it "does not hold the send lock for sends that can never be post-boundary" do
        ended = create(:payroll_calendar_period, external_pay_period_id: "ended-dec", start_date: "2026-11-01", end_date: "2026-11-15",
          pay_date: "2026-11-30", cutoff_at: guam.local(2026, 11, 23, 17), lock_mode: "scheduled", cutoff_enforcement_starts_on: "2026-10-16")
        past_event = PayrollOutboxEvent.create!(payroll_calendar_period: ended, event_type: "payroll_batch.finalized", occurred_at: now,
          payload: { event_type: "payroll_batch.finalized" })
        in_call = Queue.new
        finish = Queue.new
        results = Queue.new
        client = lambda do |*_args|
          in_call << :sending
          finish.pop(timeout: 10)
          Struct.new(:code).new("200")
        end
        worker = run_worker(Payroll::OutboxDispatcher.new(event_id: past_event.id, now: now, env: env, client: client), results)

        begin
          expect(in_call.pop(timeout: 10)).to eq(:sending)
          expect(activate_jan!(account: true).fence.state).to eq("fenced")
          finish << :done
          expect(results.pop(timeout: 10)).to include(status: "delivered")
        ensure
          finish << :done
          stop(worker)
        end
      end
    end

    it "keeps an outcome from committing part-way through an activation's inventory reads" do
      control = Payroll::LockControl.new(period: PayrollCalendarPeriod.find(period.id), now: now)
      attempt_id = control.send(:record_attempt!, admin, "change", requested_cutoff, "Move the lock")
      inventory = Payroll::PeriodOwnershipFence::Inventory
      outcome = nil
      recorder = nil

      begin
        ActiveRecord::Base.transaction do
          described_class.acquire_exclusive_lock! # what activation holds while it reads the inventory
          before = inventory.undelivered_calendar_publications_count(jan_effective_on, now: now)

          recorder = Thread.new do
            ActiveRecord::Base.connection_pool.with_connection do
              control.send(:audit!, admin, "change", requested_cutoff, "Move the lock", "failed", attempt_id: attempt_id, error: "refused")
            end
          rescue StandardError => e
            outcome = e
          end
          expect(wait_until { writer_waiting_on_fence_lock? || !recorder.alive? }).to be(true)
          expect(writer_waiting_on_fence_lock?).to be(true) # the outcome is blocked, not committed

          after = inventory.undelivered_calendar_publications_count(jan_effective_on, now: now)
          expect([ before, after ]).to eq([ 1, 1 ])
        end

        expect(recorder.join(10)).not_to be_nil
        expect(outcome).to be_nil
        expect(inventory.undelivered_calendar_publications_count(jan_effective_on, now: now)).to eq(0)
      ensure
        recorder&.join(10) || recorder&.kill
        recorder&.join(2)
      end
    end

    it "refuses a request that passes its first fence check and loses the race to activation" do
      client = instance_double(Payroll::CutoffChangeClient)
      allow(Payroll::CutoffChangeClient).to receive(:new).and_return(client)
      allow(client).to receive(:request_change)
      allow_any_instance_of(Payroll::LockControl).to receive(:validate_action!).and_wrap_original do |original, *args|
        original.call(*args).tap { activate_jan!(account: true) } # activation commits after the early check
      end

      expect { request_change! }.to raise_error(Payroll::PeriodOwnershipFence::PeriodOwnedByNative)

      expect(client).not_to have_received(:request_change)
      expect(AuditLog.where(action: Payroll::LockControl::ATTEMPTED, auditable: period)).not_to exist
      expect(PayrollPeriodOwnershipFence.sole.state).to eq("fenced")
    end
  end

  describe "FOR SHARE / FOR UPDATE concurrency serialization" do
    # Class-level so no fixture transaction pins every thread to one shared connection.
    self.use_transactional_tests = false

    around do |example|
      example.run
    ensure
      # One transaction: a cleanup error rolls the trigger drop back, so the row
      # guards are never left disabled on the test database.
      ActiveRecord::Base.transaction do
        conn = ActiveRecord::Base.connection
        conn.execute("DROP TRIGGER IF EXISTS payroll_period_ownership_fence_events_append_only ON payroll_period_ownership_fence_events")
        conn.execute("DROP TRIGGER IF EXISTS payroll_period_ownership_fences_lifecycle ON payroll_period_ownership_fences")
        conn.execute("DELETE FROM payroll_period_ownership_fence_events")
        conn.execute("DELETE FROM payroll_period_ownership_fences")
        conn.execute(PayrollPeriodOwnershipFenceGuards.schema_sql)
        conn.execute("ALTER TABLE audit_logs DISABLE TRIGGER audit_logs_append_only")
        AuditLog.where(auditable_type: "PayrollPeriodOwnershipFenceEvent").delete_all
        conn.execute("ALTER TABLE audit_logs ENABLE TRIGGER audit_logs_append_only")
        User.where(id: admin.id).delete_all
      end
    end

    it "serializes concurrent writers behind an in-flight fence activation so no write slips past the commit" do
      admin_id = admin.id
      locked = Queue.new
      proceed = Queue.new
      worker_errors = Queue.new
      writer_result = nil
      activator = writer = nil

      begin
        # Each worker records its own failure in its body, so cleanup never has to re-raise
        # through Thread#join (which would abort stopping the other worker).
        activator = Thread.new do
          ActiveRecord::Base.connection_pool.with_connection do
            ActiveRecord::Base.transaction do
              described_class.acquire_exclusive_lock!
              locked << :acquired
              proceed.pop
              PayrollPeriodOwnershipFence.create!(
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
            end
          end
        rescue StandardError => e
          worker_errors << e
        end

        acquired = locked.pop(timeout: 5)
        expect(acquired).to eq(:acquired), -> { "activator did not take the lock: #{worker_errors.pop(true).inspect}" }

        writer = Thread.new do
          ActiveRecord::Base.connection_pool.with_connection do
            ActiveRecord::Base.transaction do
              described_class.require_work_date_writable!(work_date: effective_on)
              writer_result = :allowed
            end
          rescue Payroll::PeriodOwnershipFence::PeriodOwnedByNative => e
            writer_result = e.code
          end
        rescue StandardError => e
          worker_errors << e
        end

        # The writer must be provably blocked on the advisory lock, not merely unscheduled.
        expect(wait_until { writer_waiting_on_fence_lock? || !writer.alive? }).to be(true)
        expect(writer_waiting_on_fence_lock?).to be(true)
        expect(writer_result).to be_nil

        # Commit activation; writer unblocks, reads FOR SHARE, and is refused!
        proceed << :commit
        expect(activator.join(10)).not_to be_nil
        expect(writer.join(10)).not_to be_nil

        expect(worker_errors.size).to eq(0)
        expect(writer_result).to eq("period_owned_by_native_timekeeping")
      ensure
        # Release both workers and stop each one; their errors were already captured in their
        # own bodies, so joining cannot re-raise and nothing can skip the second worker.
        proceed << :commit
        [ activator, writer ].compact.each do |thread|
          thread.join(10) || thread.kill
          thread.join(2)
        end
      end
    end
  end

  describe "fail-closed locking outside a transaction" do
    self.use_transactional_tests = false

    it "fails closed by raising LockOutsideTransactionError when called with lock: :share or FOR SHARE outside a DB transaction" do
      expect(ActiveRecord::Base.connection.transaction_open?).to be(false)

      expect { described_class.fence_for(lock: :share) }
        .to raise_error(Payroll::PeriodOwnershipFence::LockOutsideTransactionError)
      expect { described_class.fence_for(lock: "FOR SHARE") }
        .to raise_error(Payroll::PeriodOwnershipFence::LockOutsideTransactionError)
      expect { described_class.require_work_date_writable!(work_date: effective_on, lock: :share) }
        .to raise_error(Payroll::PeriodOwnershipFence::LockOutsideTransactionError)
      expect { described_class.require_period_writable!(start_date: effective_on, end_date: effective_on + 14.days, lock: :share) }
        .to raise_error(Payroll::PeriodOwnershipFence::LockOutsideTransactionError)
      expect { described_class.acquire_shared_lock! }
        .to raise_error(Payroll::PeriodOwnershipFence::LockOutsideTransactionError)
      expect { described_class.acquire_exclusive_lock! }
        .to raise_error(Payroll::PeriodOwnershipFence::LockOutsideTransactionError)

      # A requested lock is validated before any early return for missing dates.
      expect { described_class.require_period_writable!(start_date: effective_on, lock: :share) }
        .to raise_error(Payroll::PeriodOwnershipFence::LockOutsideTransactionError)
      expect { described_class.require_work_dates_writable!(work_dates: [], lock: :share) }
        .to raise_error(Payroll::PeriodOwnershipFence::LockOutsideTransactionError)
      expect { described_class.require_work_date_writable!(work_date: nil, lock: "FOR SHARE") }
        .to raise_error(Payroll::PeriodOwnershipFence::LockOutsideTransactionError)
      expect { described_class.work_date_fenced?(work_date: nil, lock: "FOR SHARE") }
        .to raise_error(Payroll::PeriodOwnershipFence::LockOutsideTransactionError)
      expect { described_class.require_work_date_writable!(work_date: effective_on, lock: :exclusive) }
        .to raise_error(ArgumentError, /Unsupported/)

      # Read-only call sites passing lock: nil succeed cleanly outside a transaction
      expect(described_class.require_period_writable!(start_date: effective_on, lock: nil)).to be_nil
      expect(described_class.require_work_dates_writable!(work_dates: [], lock: nil)).to be_nil
      expect(described_class.fence_for(lock: nil)).to be_nil
      expect(described_class.work_date_fenced?(work_date: effective_on, lock: nil)).to be(false)
    end
  end
end
