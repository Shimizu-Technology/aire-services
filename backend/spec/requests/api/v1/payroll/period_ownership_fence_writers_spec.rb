# frozen_string_literal: true

require "rails_helper"
require "openssl"
require_relative "../../../../support/database_clock_helpers"
require_relative "../../../../support/review_batch_helpers"

RSpec.describe "Period ownership fence writer enforcement", type: :request do
  include ActiveSupport::Testing::TimeHelpers
  include DatabaseClockHelpers
  include ReviewBatchHelpers

  # Outermost hook: the legacy closeout below freezes a batch at a fixed Dec 22 cutoff,
  # and PostgreSQL revision timestamps must fall before it. Ruby travel_to alone leaves
  # them on the real date, so both clocks start at a fixed pre-cutoff instant.
  around { |example| with_shifted_database_clock(ActiveSupport::TimeZone["Pacific/Guam"].local(2026, 12, 10, 9)) { example.run } }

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

  describe "a live shift whose nominal date was corrected onto a legacy date" do
    it "still takes a break and clocks out: ownership follows work_date, not the clock-in instant" do
      # Cockpit correction left work_date on legacy Dec 15 while the real clock-in stays on native Dec 16.
      shift = create(:time_entry, user: employee, time_category: category, work_date: Date.new(2026, 12, 15),
                     start_time: guam.local(2026, 12, 16, 8), clock_in_at: guam.local(2026, 12, 16, 8),
                     end_time: nil, hours: 0, status: "clocked_in", entry_method: "clock", clock_source: "kiosk")
      PayrollPeriodOwnershipFence.create!(
        id: 1, source_key: "aire_services", source_connection_uuid: connection_uuid, state: "fenced",
        native_effective_on: effective_on, activation_generation: 1, fence_nonce: SecureRandom.hex(16),
        fenced_at: Time.current, accounted_at: Time.current, proof_checksum: Digest::SHA256.hexdigest("fence"),
        in_flight_accounting: {}, updated_by_user: admin
      )

      travel_to(guam.local(2026, 12, 16, 10, 0)) do
        post "/api/v1/time_entries/start_break", headers: auth_headers(employee)
        expect(response).to have_http_status(:ok)
      end
      travel_to(guam.local(2026, 12, 16, 10, 30)) do
        post "/api/v1/time_entries/end_break", headers: auth_headers(employee)
        expect(response).to have_http_status(:ok)
      end
      travel_to(guam.local(2026, 12, 16, 12, 0)) do
        post "/api/v1/time_entries/clock_out", headers: auth_headers(employee)
        expect(response).to have_http_status(:ok)
        expect(json.dig("time_entry", "status")).to eq("completed")
      end
      expect(shift.reload.work_date).to eq(Date.new(2026, 12, 15))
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

  describe "automatic settlement routing at legacy closeout" do
    def publish_periods!
      [ calendar_payload(external_id: "dec-a-2026", start_date: "2026-12-01", end_date: "2026-12-15", pay_date: "2026-12-31",
                         prev_pay: "2026-12-15", cutoff_at: "2026-12-22T17:00:00+10:00"),
        calendar_payload(external_id: "dec-b-2026", start_date: "2026-12-16", end_date: "2026-12-31", pay_date: "2027-01-15",
                         prev_pay: "2026-12-31", cutoff_at: "2027-01-07T17:00:00+10:00") ].each do |payload|
        Payroll::CalendarPeriodPublisher.new(payload, now: guam.local(2026, 12, 5, 12, 0)).call
      end
    end

    def close_legacy_period_with_held_shift!
      create(:time_entry, user: employee, time_category: category, work_date: Date.new(2026, 12, 10),
             start_time: guam.local(2026, 12, 10, 8), end_time: guam.local(2026, 12, 10, 16),
             hours: 8, status: "completed", entry_method: "manual", approval_status: "pending")
      legacy = PayrollCalendarPeriod.find_by!(external_pay_period_id: "dec-a-2026")
      travel_to(guam.local(2026, 12, 22, 18, 0)) do
        expect(Payroll::ScheduledCutoffFinalizer.new(period_id: legacy.id, now: Time.current).call[:status]).to eq("finalized")
      end
      PayrollSettlementCase.find_by!(origin_payroll_batch: legacy.reload.payroll_batch)
    end

    it "leaves a case open and unassigned when the next regular period is native-owned" do
      publish_periods!
      activate_fence!(at: guam.local(2026, 12, 10, 9, 0))

      held = close_legacy_period_with_held_shift!

      expect(held).to have_attributes(status: "open", destination_kind: "unassigned", target_payroll_calendar_period_id: nil,
                                      target_external_pay_period_id: nil)
      expect(held.payroll_settlement_case_events.pluck(:event_type)).to eq([ "opened" ])
    end

    it "still routes the case to a legacy-owned next period (control)" do
      publish_periods!

      held = close_legacy_period_with_held_shift!

      expect(held).to have_attributes(status: "scheduled", destination_kind: "regular", target_external_pay_period_id: "dec-b-2026")
    end
  end

  describe "clock-in availability shown to phones and kiosks" do
    it "stops offering clock-in on native dates and keeps it available on legacy dates" do
      PayrollPeriodOwnershipFence.create!(
        id: 1, source_key: "aire_services", source_connection_uuid: connection_uuid, state: "fenced",
        native_effective_on: effective_on, activation_generation: 1, fence_nonce: SecureRandom.hex(16),
        fenced_at: Time.current, accounted_at: Time.current, proof_checksum: Digest::SHA256.hexdigest("fence"),
        in_flight_accounting: {}, updated_by_user: admin
      )

      travel_to(guam.local(2026, 12, 15, 9)) do
        get "/api/v1/time_entries/current_status", headers: auth_headers(employee)
        expect(json).to include("can_clock_in" => true, "clock_in_blocked_reason" => nil)
      end
      travel_to(guam.local(2026, 12, 16, 9)) do
        get "/api/v1/time_entries/current_status", headers: auth_headers(employee)
        expect(json).to include("can_clock_in" => false, "clock_in_blocked_reason" => "period_owned_by_native_timekeeping")
      end
    end
  end

  describe "employee change rejection and review corrections on native dates" do
    def seed_fence!
      PayrollPeriodOwnershipFence.create!(
        id: 1, source_key: "aire_services", source_connection_uuid: connection_uuid, state: "fenced",
        native_effective_on: effective_on, activation_generation: 1, fence_nonce: SecureRandom.hex(16),
        fenced_at: Time.current, accounted_at: Time.current, proof_checksum: Digest::SHA256.hexdigest("fence"),
        in_flight_accounting: {}, updated_by_user: admin
      )
    end

    def changed_shift(date)
      shift = create(:time_entry, user: employee, time_category: category, work_date: date, entry_method: "clock", status: "completed",
                     approval_status: "pending", clock_in_at: guam.local(date.year, date.month, date.day, 7),
                     clock_out_at: guam.local(date.year, date.month, date.day, 15),
                     start_time: guam.local(date.year, date.month, date.day, 7), end_time: guam.local(date.year, date.month, date.day, 15), hours: 8)
      shift.update!(end_time: shift.end_time + 40.minutes, clock_out_at: shift.clock_out_at + 40.minutes,
                    original_employee_change: EmployeeTimeChange.capture(shift))
      shift
    end

    def reject_change(entry)
      post "/api/v1/time_entries/#{entry.id}/reject_change", params: { expected_version: entry.reload.lock_version, note: "Original is right" },
        headers: auth_headers(admin)
    end

    it "refuses to reject an employee change on a native date and still rejects one on a legacy date" do
      native = changed_shift(Date.new(2026, 12, 16))
      legacy = changed_shift(Date.new(2026, 12, 14))
      seed_fence!
      before = native.reload.attributes

      reject_change(native)
      expect(response).to have_http_status(:conflict)
      expect(json["code"]).to eq("period_owned_by_native_timekeeping")
      expect(native.reload.attributes).to eq(before)
      expect(AuditLog.where(action: "time_entry.change_rejected")).not_to exist

      reject_change(legacy)
      expect(response).to have_http_status(:ok)
      expect(legacy.reload.original_employee_change).to be_nil
    end

    it "refuses end_clock and resubmit_denied on native dates, changing nothing, while a legacy denied shift resubmits" do
      open_native = create(:time_entry, user: employee, time_category: category, work_date: Date.new(2026, 12, 16), entry_method: "clock",
                           status: "clocked_in", clock_in_at: guam.local(2026, 12, 16, 8), start_time: guam.local(2026, 12, 16, 8),
                           end_time: nil, hours: 0)
      denied = lambda do |date|
        create(:time_entry, user: employee, time_category: category, work_date: date, entry_method: "manual", status: "completed",
               approval_status: "denied", approved_by: admin, approval_note: "No",
               start_time: guam.local(date.year, date.month, date.day, 8), end_time: guam.local(date.year, date.month, date.day, 16), hours: 8)
      end
      denied_native = denied.call(Date.new(2026, 12, 16))
      denied_legacy = denied.call(Date.new(2026, 12, 14))
      seed_fence!

      correct = lambda do |entry, review_action, **extra|
        patch "/api/v1/time_entries/#{entry.id}", headers: auth_headers(admin), as: :json, params: {
          correction_reason: "Fixing it", time_entry: { review_action: review_action, expected_version: entry.reload.lock_version }.merge(extra)
        }
      end

      [ [ open_native, "end_clock", { stop_date: "2026-12-16", end_time: "10:00", time_category_id: category.id } ],
        [ denied_native, "resubmit_denied", {} ] ].each do |entry, action, extra|
        before = entry.reload.attributes
        correct.call(entry, action, **extra)
        expect(response).to have_http_status(:conflict), action
        expect(json["code"]).to eq("period_owned_by_native_timekeeping")
        expect(entry.reload.attributes).to eq(before)
      end
      expect(AuditLog.where(action: %w[time_entry.clock_ended time_entry.denied_resubmitted])).not_to exist

      correct.call(denied_legacy, "resubmit_denied")
      expect(response).to have_http_status(:ok)
      expect(denied_legacy.reload.approval_status).to eq("pending")
    end
  end

  describe "republishing a calendar period" do
    it "refuses a publication that gives an existing native period legacy dates, leaving it unchanged" do
      native_period = Payroll::CalendarPeriodPublisher.new(
        calendar_payload(external_id: "dec-b-2026", start_date: "2026-12-16", end_date: "2026-12-31", pay_date: "2027-01-15",
                         prev_pay: "2026-12-31", cutoff_at: "2027-01-07T17:00:00+10:00"),
        now: guam.local(2026, 12, 5, 12, 0)
      ).call.period
      activate_fence!(at: guam.local(2026, 12, 10, 9, 0))
      before = native_period.reload.attributes

      # Same period id, now claiming legacy dates: the stored period is native-owned, so it stays refused.
      put "/api/v1/payroll/calendar_periods/dec-b-2026",
          params: calendar_payload(external_id: "dec-b-2026", start_date: "2026-12-01", end_date: "2026-12-15", pay_date: "2026-12-31",
                                   prev_pay: "2026-12-15", cutoff_at: "2026-12-22T17:00:00+10:00").merge(schedule_version: 2),
          headers: secret_headers, as: :json

      expect(response).to have_http_status(:conflict)
      expect(json["code"]).to eq("period_owned_by_native_timekeeping")
      expect(native_period.reload.attributes).to eq(before)
      expect(PayrollCalendarPeriodRevision.where(payroll_calendar_period: native_period).count).to eq(1)
    end
  end

  describe "payroll batch preview and CSV export" do
    def seed_fence!(effective_on: Date.new(2026, 12, 16))
      PayrollPeriodOwnershipFence.create!(
        id: 1, source_key: "aire_services", source_connection_uuid: connection_uuid, state: "fenced",
        native_effective_on: effective_on, activation_generation: 1, fence_nonce: SecureRandom.hex(16),
        fenced_at: Time.current, accounted_at: Time.current, proof_checksum: Digest::SHA256.hexdigest("fence"),
        in_flight_accounting: {}, updated_by_user: admin
      )
    end

    def preview(start_date, end_date)
      post "/api/v1/admin/payroll_batches/preview", params: { start_date: start_date, end_date: end_date },
        headers: auth_headers(admin), as: :json
      expect(response).to have_http_status(:ok)
      json
    end

    it "blocks finalization in the preview for native and boundary-overlap ranges, and leaves legacy ranges unchanged" do
      legacy_before = preview("2026-12-01", "2026-12-15")
      expect(legacy_before["can_finalize"]).to be(true)
      seed_fence!

      native = preview("2027-01-01", "2027-01-15")
      expect(native["can_finalize"]).to be(false)
      expect(native["finalization_blocked_reason"]).to include("Native Cornerstone Payroll timekeeping owns this pay period")

      overlap = preview("2026-12-10", "2026-12-20")
      expect(overlap["can_finalize"]).to be(false)
      expect(overlap["finalization_blocked_reason"]).to include("Native Cornerstone Payroll timekeeping owns this pay period")

      legacy_after = preview("2026-12-01", "2026-12-15")
      expect(legacy_after["can_finalize"]).to be(true)
      expect(legacy_after["finalization_blocked_reason"]).to eq(legacy_before["finalization_blocked_reason"])
    end

    it "refuses a CSV export of a native or boundary-overlap batch without auditing it, while a legacy export still succeeds" do
      legacy = create(:payroll_batch, start_date: Date.new(2026, 12, 1), end_date: Date.new(2026, 12, 15))
      seed_fence!
      native = create(:payroll_batch, start_date: Date.new(2026, 12, 16), end_date: Date.new(2026, 12, 31))
      overlap = create(:payroll_batch, start_date: Date.new(2026, 12, 10), end_date: Date.new(2026, 12, 20))

      [ [ native, "native" ], [ overlap, "boundary_overlap" ] ].each do |batch, ownership|
        get "/api/v1/admin/payroll_batches/#{batch.public_id}/export", headers: auth_headers(admin)
        expect(response).to have_http_status(:conflict)
        expect(json).to include("code" => "period_owned_by_native_timekeeping", "ownership" => ownership)
      end
      expect(AuditLog.where(action: "payroll_batch.exported")).not_to exist

      get "/api/v1/admin/payroll_batches/#{legacy.public_id}/export", headers: auth_headers(admin)
      expect(response).to have_http_status(:ok)
      expect(AuditLog.where(action: "payroll_batch.exported").count).to eq(1)
    end
  end

  describe "review batch undo" do
    let(:review_category) { category }
    let(:legacy_day) { Date.new(2026, 12, 14) }
    let(:native_day) { Date.new(2026, 12, 16) }

    it "refuses to move native shifts back to waiting, changes nothing, and still undoes a selected legacy subset" do
      legacy_shift = clock_shift(employee, legacy_day)
      native_shift = clock_shift(employee, native_day)
      post_review_batch(admin, [ item_for(legacy_shift), item_for(native_shift) ])
      expect(response).to have_http_status(:created)
      batch_id = json["review_batch_id"]
      PayrollPeriodOwnershipFence.create!(
        id: 1, source_key: "aire_services", source_connection_uuid: connection_uuid, state: "fenced",
        native_effective_on: effective_on, activation_generation: 1, fence_nonce: SecureRandom.hex(16),
        fenced_at: Time.current, accounted_at: Time.current, proof_checksum: Digest::SHA256.hexdigest("fence"),
        in_flight_accounting: {}, updated_by_user: admin
      )
      batch = ReviewBatch.find_by!(public_id: batch_id)
      snapshot = lambda do
        [ [ legacy_shift, native_shift ].map { |entry| entry.reload.attributes },
          batch.review_batch_items.reload.map(&:attributes), batch.reload.undone_at ]
      end
      before = snapshot.call

      [ nil, [ native_shift.id ], [ legacy_shift.id, native_shift.id ] ].each do |entry_ids|
        params = entry_ids ? { entry_ids: entry_ids } : {}
        post "/api/v1/time_entries/review_batches/#{batch_id}/undo", params: params, headers: headers_for(admin), as: :json
        expect(response).to have_http_status(:conflict)
        expect(json["code"]).to eq("period_owned_by_native_timekeeping")
        expect(snapshot.call).to eq(before)
      end
      expect(AuditLog.where(action: "time_entry.approval_undone")).not_to exist

      post "/api/v1/time_entries/review_batches/#{batch_id}/undo", params: { entry_ids: [ legacy_shift.id ] },
        headers: headers_for(admin), as: :json
      expect(response).to have_http_status(:ok)
      expect(legacy_shift.reload.approval_status).to eq("pending")
      expect(native_shift.reload.approval_status).to eq("approved")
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
      cutoff_before = post_period.reload.cutoff_at
      version_before = post_period.schedule_version
      batches_before = PayrollBatch.count
      exports_before = ReportExport.count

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
      expect(PayrollCalendarPeriod.where(external_pay_period_id: %w[jan-a-2027 overlap-2026])).not_to exist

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
      expect(post_period.reload).to have_attributes(cutoff_at: cutoff_before, schedule_version: version_before)
      expect(AuditLog.where(action: [ Payroll::LockControl::ATTEMPTED, Payroll::LockControl::REQUESTED ])).not_to exist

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
      expect(PayrollBatch.count).to eq(batches_before)

      # 5. Time summary export for post-boundary -> 409
      get "/api/v1/payroll/time_summary",
          params: { start_date: "2026-12-16", end_date: "2026-12-31" },
          headers: secret_headers
      expect(response).to have_http_status(:conflict)
      expect(json["code"]).to eq("period_owned_by_native_timekeeping")
      expect(ReportExport.count).to eq(exports_before)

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
      # The seeded Dec 10 shift is paid in the legacy batch, not silently excluded by the cutoff.
      expect(legacy_batch.payroll_batch_entries.sum(:total_hours)).to eq(8)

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
