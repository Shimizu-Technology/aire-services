# frozen_string_literal: true

require "rails_helper"
require "openssl"

RSpec.describe "Period ownership fence writer enforcement", type: :request do
  include ActiveSupport::Testing::TimeHelpers

  let(:admin) { create(:user, :admin) }
  let(:employee) { create(:user, :employee, kiosk_enabled: true, kiosk_pin: "1234", time_tracking_enabled: true) }
  let(:category) { create(:time_category) }
  let(:shared_secret) { "writer-fence-shared-secret-32-bytes" }
  let(:connection_uuid) { SecureRandom.uuid }
  let(:guam) { ActiveSupport::TimeZone["Pacific/Guam"] }
  let(:effective_on) { Date.new(2026, 12, 16) }

  def auth_headers(user)
    { "Authorization" => "Bearer test_token_#{user.id}" }
  end

  def secret_headers
    { "X-Shared-Secret" => shared_secret }
  end

  def cockpit_headers(grant_token:)
    {
      "X-Shared-Secret" => shared_secret,
      "X-Aire-Delegation-Token" => grant_token
    }
  end

  def json
    JSON.parse(response.body)
  end

  def activate_fence!(at: guam.local(2026, 12, 10, 9, 0))
    Payroll::PeriodOwnershipFence::Transitions.new(
      actor: admin,
      now: at,
      env: { "PAYROLL_SHARED_SECRET" => shared_secret }
    ).activate(
      request_id: SecureRandom.uuid,
      reason: "Fence external AIRE writes from Dec 16",
      external_fence_request: {
        "contract_version" => 1,
        "direction" => "activate_native",
        "source_key" => "aire_services",
        "source_connection_uuid" => connection_uuid,
        "native_effective_on" => effective_on.iso8601,
        "activation_generation" => 1,
        "fence_nonce" => SecureRandom.hex(16)
      },
      account_for_in_flight: true
    )
  end

  def calendar_payload(external_id:, start_date:, end_date:, pay_date:, prev_pay:, cutoff_at:, lock_mode: "scheduled")
    {
      schema_version: "2.0",
      external_pay_period_id: external_id,
      start_date: start_date,
      end_date: end_date,
      pay_date: pay_date,
      previous_regular_pay_date: prev_pay,
      cutoff_at: cutoff_at,
      cutoff_rule: "after_previous_regular_payday",
      cutoff_days: 7,
      schedule_version: 1,
      publication_id: SecureRandom.uuid,
      lock_mode: lock_mode,
      cutoff_enforcement_starts_on: "2026-10-16"
    }
  end

  before do
    employee.assigned_time_categories << category
    PayrollLockRollout.configure!(starts_on: "2026-10-16", actor: "spec", reason: "Configured for writer fence tests")
  end

  around do |example|
    previous_secret = ENV["PAYROLL_SHARED_SECRET"]
    previous_flag = ENV["PAYROLL_PERIOD_OWNERSHIP_FENCE_ENABLED"]
    ENV["PAYROLL_SHARED_SECRET"] = shared_secret
    ENV.delete("PAYROLL_PERIOD_OWNERSHIP_FENCE_ENABLED") # Dark by default — existing fence must STILL enforce!
    example.run
  ensure
    ENV["PAYROLL_SHARED_SECRET"] = previous_secret
    ENV["PAYROLL_PERIOD_OWNERSHIP_FENCE_ENABLED"] = previous_flag
  end

  describe "phone & kiosk clock writes and overnight shift ownership" do
    it "refuses post-boundary phone & kiosk clock-in (409) while allowing pre-boundary overnight shift to clock out cleanly" do
      # Clock in on Dec 15 at 10 PM BEFORE fencing
      travel_to(guam.local(2026, 12, 15, 22, 0)) do
        post "/api/v1/time_entries/clock_in",
             params: { time_category_id: category.id },
             headers: auth_headers(employee)
        expect(response).to have_http_status(:created)
      end

      # Activate fence effective 2026-12-16
      activate_fence!(at: guam.local(2026, 12, 15, 23, 0))

      # On Dec 16 at 6 AM: existing Dec 15 overnight shift CAN take break, end break, and clock out cleanly!
      travel_to(guam.local(2026, 12, 16, 2, 0)) do
        post "/api/v1/time_entries/start_break", headers: auth_headers(employee)
        expect(response).to have_http_status(:ok)
      end
      travel_to(guam.local(2026, 12, 16, 2, 30)) do
        post "/api/v1/time_entries/end_break", headers: auth_headers(employee)
        expect(response).to have_http_status(:ok)
      end
      travel_to(guam.local(2026, 12, 16, 6, 0)) do
        post "/api/v1/time_entries/clock_out", headers: auth_headers(employee)
        expect(response).to have_http_status(:ok)
        expect(json.dig("time_entry", "status")).to eq("completed")
      end

      # On Dec 16 at 8 AM: NEW phone clock-in is refused 409 period_owned_by_native_timekeeping
      travel_to(guam.local(2026, 12, 16, 8, 0)) do
        post "/api/v1/time_entries/clock_in",
             params: { time_category_id: category.id },
             headers: auth_headers(employee)
        expect(response).to have_http_status(:conflict)
        expect(json["code"]).to eq("period_owned_by_native_timekeeping")
        expect(json["ownership"]).to eq("native")

        # Kiosk clock-in with valid tokens is ALSO refused 409
        kiosk_device_token = AireKioskAccessToken.issue_for(admin)
        kiosk_employee_token = AireKioskToken.issue_for(employee)
        post "/api/v1/aire/kiosk/clock_in",
             params: {
               kiosk_access_token: kiosk_device_token,
               kiosk_token: kiosk_employee_token,
               time_category_id: category.id
             }
        expect(response).to have_http_status(:conflict)
        expect(json["code"]).to eq("period_owned_by_native_timekeeping")

        # Kiosk clock-in with INVALID token fails auth BEFORE hitting fence!
        post "/api/v1/aire/kiosk/clock_in",
             params: { kiosk_access_token: "invalid", kiosk_token: "invalid" }
        expect(response).to have_http_status(:unprocessable_content)
        expect(json["code"]).to eq("kiosk_device_revoked")
      end
    end
  end

  describe "manual time entries, edits, deletes, and approvals" do
    it "refuses post-boundary create/move/edit/delete/approve while keeping pre-boundary shifts fully writable" do
      # Create a pre-boundary shift before fencing, activate cleanly, then seed a post-boundary shift
      # directly to verify defense-in-depth writer guards on edit/approve/delete.
      pre_entry = create(:time_entry, user: employee, time_category: category,
                         work_date: Date.new(2026, 12, 15),
                         start_time: guam.local(2026, 12, 15, 8),
                         end_time: guam.local(2026, 12, 15, 16),
                         hours: 8, status: "completed", entry_method: "manual", approval_status: "pending")

      activate_fence!

      post_entry = create(:time_entry, user: employee, time_category: category,
                          work_date: Date.new(2026, 12, 16),
                          start_time: guam.local(2026, 12, 16, 8),
                          end_time: guam.local(2026, 12, 16, 16),
                          hours: 8, status: "completed", entry_method: "manual", approval_status: "pending")

      # Post-boundary manual create -> 409
      post "/api/v1/time_entries",
           params: {
             time_entry: {
               work_date: "2026-12-16",
               start_time: "09:00",
               end_time: "17:00",
               time_category_id: category.id
             }
           },
           headers: auth_headers(employee), as: :json
      expect(response).to have_http_status(:conflict)
      expect(json["code"]).to eq("period_owned_by_native_timekeeping")

      # Moving a pre-boundary entry onto a post-boundary date -> 409
      patch "/api/v1/time_entries/#{pre_entry.id}",
            params: { time_entry: { work_date: "2026-12-16", start_time: "08:00", end_time: "16:00" } },
            headers: auth_headers(admin), as: :json
      expect(response).to have_http_status(:conflict)
      expect(json["code"]).to eq("period_owned_by_native_timekeeping")

      # Editing a post-boundary entry -> 409
      patch "/api/v1/time_entries/#{post_entry.id}",
            params: { time_entry: { description: "Edited after fence" } },
            headers: auth_headers(admin), as: :json
      expect(response).to have_http_status(:conflict)
      expect(json["code"]).to eq("period_owned_by_native_timekeeping")

      # Approving a post-boundary entry: unauthorized employee STILL gets 403 first!
      post "/api/v1/time_entries/#{post_entry.id}/approve", headers: auth_headers(employee)
      expect(response).to have_http_status(:forbidden)

      # Approving a post-boundary entry as admin -> 409
      post "/api/v1/time_entries/#{post_entry.id}/approve", headers: auth_headers(admin)
      expect(response).to have_http_status(:conflict)
      expect(json["code"]).to eq("period_owned_by_native_timekeeping")

      # Deleting a post-boundary entry as admin -> 409
      delete "/api/v1/time_entries/#{post_entry.id}", headers: auth_headers(admin)
      expect(response).to have_http_status(:conflict)
      expect(json["code"]).to eq("period_owned_by_native_timekeeping")

      # Pre-boundary manual create, edit, and approval ALL SUCCEED!
      post "/api/v1/time_entries",
           params: {
             time_entry: {
               work_date: "2026-12-14",
               start_time: "08:00",
               end_time: "16:00",
               time_category_id: category.id
             }
           },
           headers: auth_headers(employee), as: :json
      expect(response).to have_http_status(:created)

      patch "/api/v1/time_entries/#{pre_entry.id}",
            params: { time_entry: { description: "Legacy correction stays open" } },
            headers: auth_headers(admin), as: :json
      expect(response).to have_http_status(:ok)

      post "/api/v1/time_entries/#{pre_entry.id}/approve", headers: auth_headers(admin)
      expect(response).to have_http_status(:ok)
      expect(pre_entry.reload.approval_status).to eq("approved")
    end
  end

  describe "calendar publications, batch finalization, exports, outbox, and cockpit" do
    it "fences post-boundary and boundary-overlap periods while preserving pre-boundary legacy closeout & receipts" do
      # Publish a post-boundary calendar BEFORE fencing so we can test ScheduledCutoffFinalizer, LockControl, Cockpit finalize, and OutboxDispatcher
      post_period = Payroll::CalendarPeriodPublisher.new(
        calendar_payload(
          external_id: "dec-b-2026",
          start_date: "2026-12-16",
          end_date: "2026-12-31",
          pay_date: "2027-01-15",
          prev_pay: "2026-12-31",
          cutoff_at: "2027-01-07T17:00:00+10:00"
        ),
        now: guam.local(2026, 12, 5, 12, 0)
      ).call.period

      # Create an approved pre-boundary time entry for legacy closeout
      create(:time_entry, user: employee, time_category: category,
             work_date: Date.new(2026, 12, 10),
             start_time: guam.local(2026, 12, 10, 8),
             end_time: guam.local(2026, 12, 10, 16),
             hours: 8, status: "completed", entry_method: "manual",
             approval_status: "approved", approved_by: admin, approved_at: Time.current,
             overtime_status: "none")

      activate_fence!(at: guam.local(2026, 12, 10, 9, 0))

      # 1. Post-boundary calendar publication -> 409
      put "/api/v1/payroll/calendar_periods/jan-a-2027",
          params: calendar_payload(
            external_id: "jan-a-2027",
            start_date: "2027-01-01",
            end_date: "2027-01-15",
            pay_date: "2027-01-31",
            prev_pay: "2027-01-15",
            cutoff_at: "2027-01-22T17:00:00+10:00"
          ),
          headers: secret_headers, as: :json
      expect(response).to have_http_status(:conflict)
      expect(json["code"]).to eq("period_owned_by_native_timekeeping")
      expect(json["ownership"]).to eq("native")

      # 2. Boundary-overlap calendar publication -> 409 (boundary_overlap)
      put "/api/v1/payroll/calendar_periods/overlap-2026",
          params: calendar_payload(
            external_id: "overlap-2026",
            start_date: "2026-12-10",
            end_date: "2026-12-20",
            pay_date: "2027-01-05",
            prev_pay: "2026-12-20",
            cutoff_at: "2026-12-27T17:00:00+10:00"
          ),
          headers: secret_headers, as: :json
      expect(response).to have_http_status(:conflict)
      expect(json["code"]).to eq("period_owned_by_native_timekeeping")
      expect(json["ownership"]).to eq("boundary_overlap")

      # 3. LockControl change_lock_time on post-boundary period -> 409
      post "/api/v1/payroll_cutoff/lock_time",
           params: {
             external_pay_period_id: post_period.external_pay_period_id,
             lock_action: "change",
             cutoff_at: "2027-01-08T17:00:00+10:00",
             reason: "Move cutoff",
             publication_id: post_period.publication_id
           },
           headers: auth_headers(admin), as: :json
      expect(response).to have_http_status(:conflict)
      expect(json["code"]).to eq("period_owned_by_native_timekeeping")

      # 4. Admin batch finalization for post-boundary AND boundary-overlap -> 409
      post "/api/v1/admin/payroll_batches",
           params: { start_date: "2027-01-01", end_date: "2027-01-15" },
           headers: auth_headers(admin), as: :json
      expect(response).to have_http_status(:conflict)
      expect(json["code"]).to eq("period_owned_by_native_timekeeping")
      expect(json["ownership"]).to eq("native")

      post "/api/v1/admin/payroll_batches",
           params: { start_date: "2026-12-10", end_date: "2026-12-20" },
           headers: auth_headers(admin), as: :json
      expect(response).to have_http_status(:conflict)
      expect(json["code"]).to eq("period_owned_by_native_timekeeping")
      expect(json["ownership"]).to eq("boundary_overlap")

      # 5. Time summary export for post-boundary -> 409
      get "/api/v1/payroll/time_summary",
          params: { start_date: "2026-12-16", end_date: "2026-12-31" },
          headers: secret_headers
      expect(response).to have_http_status(:conflict)
      expect(json["code"]).to eq("period_owned_by_native_timekeeping")

      # 6. Background ScheduledCutoffFinalizer returns status: "fenced" without creating a batch
      travel_to(guam.local(2027, 1, 7, 18, 0)) do
        finalizer_result = Payroll::ScheduledCutoffFinalizer.new(period_id: post_period.id, now: Time.current).call
        expect(finalizer_result[:status]).to eq("fenced")
        expect(finalizer_result[:code]).to eq("period_owned_by_native_timekeeping")
        expect(post_period.reload.status).to eq("scheduled")
      end

      # 7. Background OutboxDispatcher refuses to deliver post-boundary outbox event
      outbox_event = post_period.payroll_outbox_events.create!(
        event_type: "payroll_batch.finalized",
        occurred_at: Time.current,
        next_delivery_attempt_at: Time.current - 1.minute,
        payload: { event_type: "payroll_batch.finalized" }
      )
      dispatch_result = Payroll::OutboxDispatcher.new(event_id: outbox_event.id, now: Time.current).call
      expect(dispatch_result[:status]).to eq("fenced")
      expect(outbox_event.reload.delivery_status).to eq("pending")

      # 8. Background CutoffApprovalReminder returns fenced for post-boundary period
      reminder_result = Payroll::CutoffApprovalReminder.new(period: post_period, now: guam.local(2027, 1, 6, 9, 0)).call
      expect(reminder_result[:status]).to eq("fenced")

      # 9. Cockpit finalize on post-boundary period -> 409
      grant = PayrollIntegrationGrant.issue!(user: admin, capabilities: %w[payroll_finalization time_correction settlement_case_management])
      travel_to(guam.local(2027, 1, 7, 18, 0)) do
        post "/api/v1/payroll/cockpit/periods/#{post_period.external_pay_period_id}/finalize",
             params: { command_id: SecureRandom.uuid, expected_version: post_period.lock_version, reason: "Try finalize" },
             headers: cockpit_headers(grant_token: grant.issued_token), as: :json
        expect(response).to have_http_status(:conflict)
        expect(json["code"]).to eq("period_owned_by_native_timekeeping")
      end

      # 10. PRE-BOUNDARY LEGACY PERIODS STAY COMPLETELY OPEN!
      travel_to(guam.local(2026, 12, 12, 10, 0)) do
        # Legacy calendar publication succeeds
        put "/api/v1/payroll/calendar_periods/dec-a-2026",
            params: calendar_payload(
              external_id: "dec-a-2026",
              start_date: "2026-12-01",
              end_date: "2026-12-15",
              pay_date: "2026-12-31",
              prev_pay: "2026-12-15",
              cutoff_at: "2026-12-22T17:00:00+10:00"
            ),
            headers: secret_headers, as: :json
        expect(response).to have_http_status(:created)

        # Legacy time summary succeeds
        get "/api/v1/payroll/time_summary",
            params: { start_date: "2026-12-01", end_date: "2026-12-15" },
            headers: secret_headers
        expect(response).to have_http_status(:ok)
      end

      # Legacy scheduled finalization succeeds at cutoff!
      legacy_period = PayrollCalendarPeriod.find_by!(external_pay_period_id: "dec-a-2026")
      travel_to(guam.local(2026, 12, 22, 18, 0)) do
        legacy_final = Payroll::ScheduledCutoffFinalizer.new(period_id: legacy_period.id, now: Time.current).call
        expect(legacy_final[:status]).to eq("finalized")
      end

      legacy_batch = legacy_period.reload.payroll_batch
      expect(legacy_batch).to be_present

      # Legacy batch CSV export succeeds!
      get "/api/v1/admin/payroll_batches/#{legacy_batch.public_id}/export", headers: auth_headers(admin)
      expect(response).to have_http_status(:ok)

      # Legacy batch processing receipt succeeds!
      post "/api/v1/payroll/batches/#{legacy_batch.public_id}/processing_events",
           params: {
             event_id: SecureRandom.uuid,
             status: "committed",
             occurred_at: Time.current.iso8601,
             external_system: "cornerstone_payroll",
             external_pay_period_id: legacy_period.external_pay_period_id
           },
           headers: secret_headers, as: :json
      expect(response).to have_http_status(:created)

      # 11. Cockpit time_entry_correction moving a legacy shift onto >= 2026-12-16 -> 409
      legacy_entry = TimeEntry.find_by!(work_date: Date.new(2026, 12, 10))
      post "/api/v1/payroll/cockpit/time_entries/#{legacy_entry.id}/correction",
           params: {
             command_id: SecureRandom.uuid,
             expected_version: legacy_entry.lock_version,
             reason: "Move shift into native period",
             work_date: "2026-12-16"
           },
           headers: cockpit_headers(grant_token: grant.issued_token), as: :json
      expect(response).to have_http_status(:conflict)
      expect(json["code"]).to eq("period_owned_by_native_timekeeping")

      # 12. SettlementCaseRouter refuses routing into a native-owned regular period
      settlement_case = PayrollSettlementCase.create!(
        public_id: "PSC-TEST-001",
        origin_payroll_batch: legacy_batch,
        source_time_entry_id: legacy_entry.id,
        source_time_entry_version: legacy_entry.lock_version,
        source_user_id: employee.id,
        source_user_uuid: employee.payroll_integration_uuid,
        origin_reason: "pending_approval",
        status: "open",
        destination_kind: "unassigned",
        original_work_date: Date.new(2026, 12, 10),
        action_due_on: Date.new(2026, 12, 31),
        owner_role: "aire_admins",
        held_total_hours: 8
      )
      expect do
        Payroll::SettlementCaseRouter.new(
          settlement_case: settlement_case,
          destination_kind: "regular",
          target_external_pay_period_id: post_period.external_pay_period_id,
          action_due_on: "2027-01-15",
          assigned_to_id: nil,
          reason: "Try route to native period",
          actor: admin
        ).call
      end.to raise_error(Payroll::PeriodOwnershipFence::PeriodOwnedByNative)

      # 13. Verified release reopens post-boundary AIRE clock-in and calendar publication
      release_at = guam.local(2026, 12, 16, 7, 0)
      release_payload = {
        "contract_version" => 1,
        "direction" => "release_external",
        "source_key" => "aire_services",
        "source_connection_uuid" => connection_uuid,
        "native_effective_on" => effective_on.iso8601,
        "activation_generation" => 2,
        "fence_nonce" => SecureRandom.hex(16),
        "native_writer_fenced" => true,
        "native_fenced_at" => (release_at - 10.minutes).utc.iso8601,
        "native_in_flight" => { "open_shifts" => 0, "unclosed_native_periods" => 0, "uncovered_native_shifts" => 0 },
        "released_at" => release_at.utc.iso8601
      }
      release_checksum = Payroll::CanonicalPayload.checksum(release_payload)
      release_payload["checksum"] = release_checksum
      release_payload["signature"] = OpenSSL::HMAC.hexdigest("SHA256", shared_secret, release_checksum)

      Payroll::PeriodOwnershipFence::Transitions.new(
        actor: admin,
        now: release_at,
        env: { "PAYROLL_SHARED_SECRET" => shared_secret }
      ).release(
        request_id: SecureRandom.uuid,
        reason: "Verified rollback complete",
        external_release: release_payload
      )

      travel_to(guam.local(2026, 12, 16, 8, 30)) do
        post "/api/v1/time_entries/clock_in",
             params: { time_category_id: category.id },
             headers: auth_headers(employee)
        expect(response).to have_http_status(:created)
      end
    end
  end
end
