# frozen_string_literal: true

require "rails_helper"
require "openssl"

RSpec.describe "Api::V1::Admin::PayrollPeriodOwnershipFences", type: :request do
  include ActiveSupport::Testing::TimeHelpers

  let(:owner) { create(:user, :owner) }
  let(:admin) { create(:user, :admin) }
  let(:manager) { create(:user, :manager) }
  let(:employee) { create(:user, :employee) }
  let(:shared_secret) { "request-spec-shared-secret-value-32-bytes" }
  let(:connection_uuid) { SecureRandom.uuid }
  let(:nonce) { SecureRandom.hex(16) }
  let(:guam) { ActiveSupport::TimeZone["Pacific/Guam"] }
  let(:now) { guam.local(2026, 12, 10, 10, 0, 0) }
  let(:effective_on) { Date.new(2026, 12, 16) }

  def auth_headers(user)
    { "Authorization" => "Bearer test_token_#{user.id}" }
  end

  def json
    JSON.parse(response.body)
  end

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

  def signed_release(overrides = {})
    payload = {
      "contract_version" => 1,
      "direction" => "release_external",
      "source_key" => "aire_services",
      "source_connection_uuid" => connection_uuid,
      "native_effective_on" => effective_on.iso8601,
      "activation_generation" => 2,
      "fence_nonce" => SecureRandom.hex(16),
      "native_writer_fenced" => true,
      "native_fenced_at" => (now + 10.minutes).utc.iso8601,
      "native_in_flight" => {
        "open_shifts" => 0,
        "unclosed_native_periods" => 0,
        "uncovered_native_shifts" => 0
      },
      "released_at" => (now + 15.minutes).utc.iso8601
    }.merge(overrides)
    checksum = Payroll::CanonicalPayload.checksum(payload.except("checksum", "signature"))
    payload["checksum"] = checksum
    payload["signature"] = OpenSSL::HMAC.hexdigest("SHA256", shared_secret, checksum)
    payload
  end

  around do |example|
    previous_flag = ENV["PAYROLL_PERIOD_OWNERSHIP_FENCE_ENABLED"]
    previous_secret = ENV["PAYROLL_SHARED_SECRET"]
    travel_to(now) do
      example.run
    end
  ensure
    ENV["PAYROLL_PERIOD_OWNERSHIP_FENCE_ENABLED"] = previous_flag
    ENV["PAYROLL_SHARED_SECRET"] = previous_secret
  end

  describe "RBAC, dark gate, and Cache-Control headers" do
    it "refuses unauthenticated with 401 and managers/employees with 403 BEFORE checking dark gate" do
      ENV["PAYROLL_PERIOD_OWNERSHIP_FENCE_ENABLED"] = "false"

      get "/api/v1/admin/payroll_period_ownership_fence"
      expect(response).to have_http_status(:unauthorized)
      expect(response.headers["Cache-Control"]).to eq("private, no-store")

      [ manager, employee ].each do |user|
        get "/api/v1/admin/payroll_period_ownership_fence", headers: auth_headers(user)
        expect(response).to have_http_status(:forbidden)
        expect(response.headers["Cache-Control"]).to eq("private, no-store")

        post "/api/v1/admin/payroll_period_ownership_fence/activate",
             params: { request_id: SecureRandom.uuid, reason: "Unauthorized", external_fence_request: fence_request },
             headers: auth_headers(user), as: :json
        expect(response).to have_http_status(:forbidden)
        expect(response.headers["Cache-Control"]).to eq("private, no-store")
      end
    end

    it "returns 404 to admins/owners when PAYROLL_PERIOD_OWNERSHIP_FENCE_ENABLED is not true" do
      ENV.delete("PAYROLL_PERIOD_OWNERSHIP_FENCE_ENABLED")

      [ owner, admin ].each do |user|
        get "/api/v1/admin/payroll_period_ownership_fence", headers: auth_headers(user)
        expect(response).to have_http_status(:not_found)
        expect(json["code"]).to eq("period_ownership_fence_disabled")
        expect(response.headers["Cache-Control"]).to eq("private, no-store")

        get "/api/v1/admin/payroll_period_ownership_fence/inventory",
            params: { native_effective_on: effective_on.iso8601 },
            headers: auth_headers(user)
        expect(response).to have_http_status(:not_found)

        post "/api/v1/admin/payroll_period_ownership_fence/activate",
             params: { request_id: SecureRandom.uuid, reason: "Dark", external_fence_request: fence_request },
             headers: auth_headers(user), as: :json
        expect(response).to have_http_status(:not_found)

        post "/api/v1/admin/payroll_period_ownership_fence/release",
             params: { request_id: SecureRandom.uuid, reason: "Dark", external_release: signed_release },
             headers: auth_headers(user), as: :json
        expect(response).to have_http_status(:not_found)
      end
    end
  end

  describe "gate value and input bounds" do
    before { ENV["PAYROLL_SHARED_SECRET"] = shared_secret }

    it "keeps every endpoint dark for an unrecognized flag value that Rails' boolean cast would treat as true" do
      ENV["PAYROLL_PERIOD_OWNERSHIP_FENCE_ENABLED"] = "disabled"

      get "/api/v1/admin/payroll_period_ownership_fence", headers: auth_headers(admin)
      expect(response).to have_http_status(:not_found)
      expect(json["code"]).to eq("period_ownership_fence_disabled")

      post "/api/v1/admin/payroll_period_ownership_fence/activate",
           params: { request_id: SecureRandom.uuid, reason: "Dark", external_fence_request: fence_request },
           headers: auth_headers(admin), as: :json
      expect(response).to have_http_status(:not_found)
      expect(PayrollPeriodOwnershipFence.count).to eq(0)
    end

    it "refuses an explicit null or non-boolean account_for_in_flight, and treats an omitted key as false" do
      ENV["PAYROLL_PERIOD_OWNERSHIP_FENCE_ENABLED"] = "true"

      [ nil, "disabled", "true", 1 ].each do |bad|
        post "/api/v1/admin/payroll_period_ownership_fence/activate",
             params: { request_id: SecureRandom.uuid, reason: "Typed", account_for_in_flight: bad, external_fence_request: fence_request },
             headers: auth_headers(admin), as: :json
        expect(response).to have_http_status(:unprocessable_entity), bad.inspect
        expect(json["code"]).to eq("invalid_fence_request")
      end
      expect(PayrollPeriodOwnershipFenceEvent.count).to eq(0)

      # With unaccounted work present, an omitted key behaves as false (409) and only an explicit true succeeds.
      ReportExport.create!(export_type: "payroll_time_summary", readiness_status: "complete", state: "active",
        start_date: effective_on, end_date: effective_on + 15.days, checksum: Digest::SHA256.hexdigest("summary"),
        generated_at: now, last_downloaded_at: now)
      post "/api/v1/admin/payroll_period_ownership_fence/activate",
           params: { request_id: SecureRandom.uuid, reason: "Omitted", external_fence_request: fence_request },
           headers: auth_headers(admin), as: :json
      expect(response).to have_http_status(:conflict)
      expect(json["code"]).to eq("external_in_flight_unaccounted")

      post "/api/v1/admin/payroll_period_ownership_fence/activate",
           params: { request_id: SecureRandom.uuid, reason: "Explicit", account_for_in_flight: true, external_fence_request: fence_request },
           headers: auth_headers(admin), as: :json
      expect(response).to have_http_status(:created)
    end

    it "applies the same precreated_drafts range to inventory and activation" do
      ENV["PAYROLL_PERIOD_OWNERSHIP_FENCE_ENABLED"] = "true"

      [ "2147483648", "-1", "abc", "1_0", "1.5" ].each do |value|
        get "/api/v1/admin/payroll_period_ownership_fence/inventory",
            params: { native_effective_on: "2026-12-16", precreated_drafts: value }, headers: auth_headers(admin)
        expect(response).to have_http_status(:unprocessable_entity), value
        expect(json["code"]).to eq("invalid_fence_request")
      end

      post "/api/v1/admin/payroll_period_ownership_fence/activate",
           params: { request_id: SecureRandom.uuid, reason: "Too many drafts", precreated_drafts: 2_147_483_648,
                     external_fence_request: fence_request },
           headers: auth_headers(admin), as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(json["code"]).to eq("invalid_fence_request")

      [ "1", "2147483647", "" ].each do |value|
        get "/api/v1/admin/payroll_period_ownership_fence/inventory",
            params: { native_effective_on: "2026-12-16", precreated_drafts: value }, headers: auth_headers(admin)
        expect(response).to have_http_status(:ok), value
      end
      expect(json.dig("in_flight", "precreated_drafts")).to eq(0)
    end
  end

  describe "full two-sided handshake over HTTP" do
    before do
      ENV["PAYROLL_PERIOD_OWNERSHIP_FENCE_ENABLED"] = "true"
      ENV["PAYROLL_SHARED_SECRET"] = shared_secret
    end

    it "completes GET -> inventory -> activate -> idempotent replay -> release -> stale release refusal" do
      # 1. GET unconfigured
      get "/api/v1/admin/payroll_period_ownership_fence", headers: auth_headers(owner)
      expect(response).to have_http_status(:ok)
      expect(response.headers["Cache-Control"]).to eq("private, no-store")
      expect(json).to include("configured" => false, "fence" => nil, "recent_events" => [])

      # 2. GET inventory for proposed effective date
      get "/api/v1/admin/payroll_period_ownership_fence/inventory",
          params: { native_effective_on: "2026-12-16", precreated_drafts: 1 },
          headers: auth_headers(admin)
      expect(response).to have_http_status(:ok)
      expect(json["in_flight"]).to eq(
        "open_shifts" => 0,
        "pending_finalizers" => 0,
        "in_flight_batches" => 0,
        "in_flight_imports" => 0,
        "undelivered_calendar_publications" => 0,
        "precreated_drafts" => 1
      )
      expect(json["post_boundary_time_entries"]).to eq(0)

      # 3. POST activate
      activate_request_id = SecureRandom.uuid
      post "/api/v1/admin/payroll_period_ownership_fence/activate",
           params: {
             request_id: activate_request_id,
             reason: "Hand off Dec 16 periods to Cornerstone Payroll",
             external_fence_request: fence_request,
             precreated_drafts: 1
           },
           headers: auth_headers(admin), as: :json
      expect(response).to have_http_status(:created)
      expect(response.headers["Cache-Control"]).to eq("private, no-store")
      expect(response.headers["X-Idempotent-Replay"]).to be_nil

      verification = json["external_fence_verification"]
      expect(verification).to be_present
      expect(verification["external_writes_fenced"]).to be(true)
      expect(verification["in_flight"]["precreated_drafts"]).to eq("observed" => 1, "accounted" => 1)
      expect(verification["signature"]).to eq(OpenSSL::HMAC.hexdigest("SHA256", shared_secret, verification["checksum"]))

      # 4. Idempotent replay of activate returns 200 with X-Idempotent-Replay: true and identical proof
      post "/api/v1/admin/payroll_period_ownership_fence/activate",
           params: {
             request_id: activate_request_id,
             reason: "Hand off Dec 16 periods to Cornerstone Payroll",
             external_fence_request: fence_request,
             precreated_drafts: 1
           },
           headers: auth_headers(admin), as: :json
      expect(response).to have_http_status(:ok)
      expect(response.headers["X-Idempotent-Replay"]).to eq("true")
      expect(json["external_fence_verification"]).to eq(verification)

      # 5. Reusing activate's request_id for release fails with 409 request_reused
      travel 20.minutes
      gen2_release = signed_release("activation_generation" => 2)
      post "/api/v1/admin/payroll_period_ownership_fence/release",
           params: { request_id: activate_request_id, reason: "Reuse ID", external_release: gen2_release },
           headers: auth_headers(admin), as: :json
      expect(response).to have_http_status(:conflict)
      expect(json["code"]).to eq("request_reused")

      # 6. POST release with valid Payroll external_release
      release_request_id = SecureRandom.uuid
      post "/api/v1/admin/payroll_period_ownership_fence/release",
           params: {
             request_id: release_request_id,
             reason: "Rollback verified by Cornerstone Payroll",
             external_release: gen2_release
           },
           headers: auth_headers(owner), as: :json
      expect(response).to have_http_status(:ok)
      expect(json.dig("fence", "state")).to eq("legacy_open")
      expect(json.dig("fence", "activation_generation")).to eq(2)
      expect(json.dig("fence", "enforcing")).to be(false)

      # 7. Stale release retry with new request_id returns 409 stale_fence_generation
      post "/api/v1/admin/payroll_period_ownership_fence/release",
           params: {
             request_id: SecureRandom.uuid,
             reason: "Delayed stale release",
             external_release: gen2_release
           },
           headers: auth_headers(owner), as: :json
      expect(response).to have_http_status(:conflict)
      expect(json["code"]).to eq("stale_fence_generation")

      # 8. GET shows recent events including activation, release, and stale refusal
      get "/api/v1/admin/payroll_period_ownership_fence", headers: auth_headers(owner)
      expect(response).to have_http_status(:ok)
      expect(json["post_boundary_time_entries"]).to eq(0)
      expect(json["recent_events"].map { |e| e["event_type"] })
        .to include("activation_applied", "release_applied", "stale_generation_rejected")
    end

    it "serializes fence, event and proof from the transition's own result" do
      expect(Payroll::PeriodOwnershipFence::Presenter).to receive(:show)
        .with(fence: an_instance_of(PayrollPeriodOwnershipFence)).and_call_original

      post "/api/v1/admin/payroll_period_ownership_fence/activate",
           params: { request_id: SecureRandom.uuid, reason: "Activate", external_fence_request: fence_request },
           headers: auth_headers(owner), as: :json

      expect(response).to have_http_status(:created)
      expect(json.dig("fence", "activation_generation")).to eq(json.dig("event", "activation_generation"))
      expect(json.dig("fence", "proof_checksum")).to eq(json.dig("external_fence_verification", "checksum"))
    end

    it "surfaces post_boundary_time_entries on inventory and returns 409 post_boundary_time_exists or 422 generation errors over HTTP" do
      category = create(:time_category)
      post_entry = create(:time_entry, user: employee, time_category: category,
                          work_date: effective_on,
                          start_time: guam.local(2026, 12, 16, 8),
                          end_time: guam.local(2026, 12, 16, 12),
                          hours: 4, status: "completed", entry_method: "manual",
                          approval_status: "approved", approved_by: admin, approved_at: now)

      get "/api/v1/admin/payroll_period_ownership_fence/inventory",
          params: { native_effective_on: effective_on.iso8601 },
          headers: auth_headers(admin)
      expect(response).to have_http_status(:ok)
      expect(json["post_boundary_time_entries"]).to eq(1)
      expect(json["in_flight"].keys).to match_array(Payroll::PeriodOwnershipFence::Proof::IN_FLIGHT_CATEGORIES)

      post "/api/v1/admin/payroll_period_ownership_fence/activate",
           params: {
             request_id: SecureRandom.uuid,
             reason: "Activate with finished post-boundary entry",
             external_fence_request: fence_request
           },
           headers: auth_headers(admin), as: :json
      expect(response).to have_http_status(:conflict)
      expect(json["code"]).to eq("post_boundary_time_exists")
      expect(json["time_entry_ids"]).to eq([ post_entry.id ])

      # Oversized int4 generation returns 422 (never 500)
      post "/api/v1/admin/payroll_period_ownership_fence/activate",
           params: {
             request_id: SecureRandom.uuid,
             reason: "Int4 overflow generation",
             external_fence_request: fence_request("activation_generation" => 2_147_483_648)
           },
           headers: auth_headers(admin), as: :json
      expect(response).to have_http_status(:unprocessable_content)
      expect(json["code"]).to eq("invalid_fence_request")

      # Excessive generation jump returns 422
      post "/api/v1/admin/payroll_period_ownership_fence/activate",
           params: {
             request_id: SecureRandom.uuid,
             reason: "Excessive generation jump",
             external_fence_request: fence_request("activation_generation" => 10)
           },
           headers: auth_headers(admin), as: :json
      expect(response).to have_http_status(:unprocessable_content)
      expect(json["code"]).to eq("generation_jump_too_large")
    end
  end
end
