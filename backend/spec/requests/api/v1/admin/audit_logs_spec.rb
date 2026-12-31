# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Api::V1::Admin::AuditLogs", type: :request do
  let(:admin) { create(:user, :admin) }
  let(:employee) { create(:user, :employee) }
  let(:auth_headers_for) { ->(user) { { "Authorization" => "Bearer test_token_#{user.id}" } } }

  def json
    JSON.parse(response.body, symbolize_names: true)
  end

  before do
    AuditLog.record!(
      action: "time_entry.approved",
      actor: admin,
      subject_type: "TimeEntry",
      subject_id: 44,
      subject_name: "8 hours on 2026-08-29",
      event_category: "approvals",
      source: "admin",
      metadata: { review_note: "Verified" }
    )
    AuditLog.record!(
      action: "user.updated",
      actor: admin,
      auditable: employee,
      event_category: "users",
      metadata: { changed_fields: [ "role" ] }
    )
    Current.reset
  end

  it "returns newest-first, filterable event details to admins" do
    get "/api/v1/admin/audit_logs",
        params: { event_category: "approvals", search: "8 hours" },
        headers: auth_headers_for[admin]

    expect(response).to have_http_status(:ok)
    expect(json.dig(:pagination, :total)).to eq(1)
    expect(json.dig(:audit_logs, 0)).to include(
      action: "time_entry.approved",
      event_category: "approvals",
      source: "admin"
    )
    expect(json.dig(:audit_logs, 0, :actor, :name)).to eq(admin.full_name)
    expect(json.dig(:audit_logs, 0, :details, :review_note)).to eq("Verified")
  end

  it "returns the exact older event independently of list pagination" do
    event = AuditLog.find_by!(action: "time_entry.approved")
    get "/api/v1/admin/audit_logs/#{event.id}", headers: auth_headers_for[admin]

    expect(response).to have_http_status(:ok)
    expect(json).to include(id: event.id, action: "time_entry.approved")
    expect(json.dig(:details, :review_note)).to eq("Verified")
  end

  it "protects individual event evidence from non-admin access" do
    event = AuditLog.find_by!(action: "time_entry.approved")
    get "/api/v1/admin/audit_logs/#{event.id}", headers: auth_headers_for[employee]
    expect(response).to have_http_status(:forbidden)
  end

  it "returns not found for a missing event without substituting a recent event" do
    get "/api/v1/admin/audit_logs/999999999", headers: auth_headers_for[admin]
    expect(response).to have_http_status(:not_found)
  end

  it "matches human-readable searches to underscored actions and compact record types" do
    get "/api/v1/admin/audit_logs", params: { search: "time entry" }, headers: auth_headers_for[admin]

    expect(response).to have_http_status(:ok)
    expect(json.dig(:pagination, :total)).to eq(1)
    expect(json.dig(:audit_logs, 0, :action)).to eq("time_entry.approved")
  end

  it "lets managers read only an editable shift history, never the global log or export" do
    manager = create(:user, :manager)
    shift = create(:time_entry, user: employee)
    Current.request_id = "private-request"
    Current.ip_address = "192.0.2.1"
    Current.user_agent = "private-browser"
    event = AuditLog.record!(action: "time_entry.updated", auditable: shift, actor: admin,
      metadata: { employee_email: employee.email, nested: { actor_email: admin.email }, note: "Contact #{admin.email}" })
    Current.reset
    filters = { subject_type: "TimeEntry", subject_id: shift.id }
    get "/api/v1/admin/audit_logs", params: filters, headers: auth_headers_for[manager]
    expect(response).to have_http_status(:ok)
    expect(json[:audit_logs].map { |row| row[:id] }).to eq([ event.id ])
    row = json[:audit_logs].first
    expect(row).not_to have_key(:request)
    expect(row[:actor]).not_to have_key(:email)
    expect(response.body).not_to include(admin.email, employee.email, "192.0.2.1", "private-browser", "private-request")
    get "/api/v1/admin/audit_logs/#{event.id}", params: filters, headers: auth_headers_for[manager]
    expect(response).to have_http_status(:ok)
    expect(json).not_to have_key(:request)
    expect(response.body).not_to include(admin.email, employee.email, "192.0.2.1", "private-browser", "private-request")
    get "/api/v1/admin/audit_logs", headers: auth_headers_for[manager]
    expect(response).to have_http_status(:forbidden)
    get "/api/v1/admin/audit_logs", params: { subject_type: "User", subject_id: employee.id }, headers: auth_headers_for[manager]
    expect(response).to have_http_status(:forbidden)
    other_shift = create(:time_entry, user: employee)
    expect(other_shift.editable_by?(manager)).to be(true)
    get "/api/v1/admin/audit_logs/#{event.id}", params: { subject_type: "TimeEntry", subject_id: other_shift.id }, headers: auth_headers_for[manager]
    expect(response).to have_http_status(:forbidden)
    get "/api/v1/admin/audit_logs/export", params: filters, headers: auth_headers_for[manager]
    expect(response).to have_http_status(:forbidden)
    # Managers currently edit all team shifts. Respect the model policy if that scope narrows.
    allow_any_instance_of(TimeEntry).to receive(:editable_by?).and_return(false)
    get "/api/v1/admin/audit_logs", params: filters, headers: auth_headers_for[manager]
    expect(response).to have_http_status(:forbidden)
  end

  it "blocks non-admin staff" do
    get "/api/v1/admin/audit_logs", headers: auth_headers_for[employee]

    expect(response).to have_http_status(:forbidden)
  end

  it "rejects malformed record and date filters without querying invalid values" do
    get "/api/v1/admin/audit_logs", params: { subject_id: "not-a-number" }, headers: auth_headers_for[admin]
    expect(response).to have_http_status(:bad_request)

    get "/api/v1/admin/audit_logs", params: { from: "not-a-date" }, headers: auth_headers_for[admin]
    expect(response).to have_http_status(:bad_request)
  end

  it "exports the filtered snapshot and records the export separately" do
    malicious = create(:user, :employee, first_name: "=FORMULA", last_name: "Person")
    AuditLog.record!(action: "user.updated", auditable: malicious, actor: admin, event_category: "users")
    AuditLog.record!(
      action: "user.updated",
      actor: admin,
      subject_type: "User",
      subject_id: 999_999,
      subject_name: " @FORMULA",
      event_category: "users"
    )
    Current.reset

    expect do
      get "/api/v1/admin/audit_logs/export",
          params: { event_category: "users", from: Date.current - 30, to: Date.current + 1 },
          headers: auth_headers_for[admin]
    end.to change { AuditLog.where(action: "audit_history.exported").count }.by(1)

    expect(response).to have_http_status(:ok)
    expect(response.media_type).to eq("text/csv")
    expect(response.body).to include("Occurred at,Actor")
    expect(response.body).to include("'=FORMULA Person")
    expect(response.body).to include("' @FORMULA")
    expect(response.body).not_to include("audit_history.exported")
  end

  it "requires a bounded export window" do
    get "/api/v1/admin/audit_logs/export", headers: auth_headers_for[admin]
    expect(response).to have_http_status(:bad_request)

    get "/api/v1/admin/audit_logs/export",
        params: { from: "2025-01-01", to: "2026-12-31" },
        headers: auth_headers_for[admin]
    expect(response).to have_http_status(:bad_request)
  end

  it "accepts 366 inclusive days and rejects 367 inclusive days" do
    get "/api/v1/admin/audit_logs/export",
        params: { from: "2026-01-01", to: "2027-01-01" },
        headers: auth_headers_for[admin]
    expect(response).to have_http_status(:ok)

    get "/api/v1/admin/audit_logs/export",
        params: { from: "2026-01-01", to: "2027-01-02" },
        headers: auth_headers_for[admin]
    expect(response).to have_http_status(:bad_request)
  end

  it "rejects exports above the row limit" do
    stub_const("Api::V1::Admin::AuditLogsController::EXPORT_ROW_LIMIT", 1)

    get "/api/v1/admin/audit_logs/export",
        params: { from: Date.current - 30, to: Date.current + 1 },
        headers: auth_headers_for[admin]

    expect(response).to have_http_status(:unprocessable_entity)
    expect(json.fetch(:error)).to match(/limited to 1 event/)
  end
end
