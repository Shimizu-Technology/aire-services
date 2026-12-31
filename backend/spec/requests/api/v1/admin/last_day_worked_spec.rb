# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Last day worked on the Team page", type: :request do
  include ActiveSupport::Testing::TimeHelpers

  let(:admin) { create(:user, :admin) }
  let(:headers) { headers_for(admin) }
  let(:today) { Time.current.in_time_zone("Pacific/Guam").to_date }

  def headers_for(user) = { "Authorization" => "Bearer test_token_#{user.id}" }

  def person(name, added: 1.year.ago, **attributes)
    create(:user, :kiosk_only, first_name: name, last_name: "Reyes", created_at: added, **attributes)
  end

  def shift(user, date, **attributes)
    create(:time_entry, user: user, work_date: date, entry_method: "clock", status: "completed", **attributes)
  end

  def team
    get "/api/v1/admin/users", headers: headers
    expect(response).to have_http_status(:ok)
    response.parsed_body.fetch("users").index_by { |row| row.fetch("first_name") }
  end

  def shown(user)
    get "/api/v1/admin/users/#{user.id}", headers: headers
    response.parsed_body.fetch("user")
  end

  it "shows the latest work date the same way on the list and the person's page" do
    ana = person("Ana")
    shift(ana, today - 20)
    shift(ana, today - 9)
    person("Ben", added: Time.current)

    expect(team.transform_values { |row| row.values_at("last_day_worked_on", "no_recent_hours") }).to include(
      "Ana" => [ (today - 9).iso8601, false ], "Ben" => [ nil, false ]
    )
    expect(shown(ana)).to include("last_day_worked_on" => (today - 9).iso8601, "no_recent_hours" => false)
  end

  it "counts hours typed in by hand, waiting or approved, and a clock still running" do
    { "Typed" => { entry_method: "manual", approval_status: "approved" },
      "Waiting" => { entry_method: "manual", approval_status: "pending" },
      "Running" => { status: "clocked_in", end_time: nil, hours: 0 } }.each do |name, attributes|
      shift(person(name), today - 1, **attributes)
    end

    expect(team.slice("Typed", "Waiting", "Running").values.map { |row| row["last_day_worked_on"] }.uniq).to eq([ (today - 1).iso8601 ])
  end

  it "ignores deleted, denied and future shifts" do
    ana = person("Ana")
    shift(ana, today - 70)
    shift(ana, today - 3).destroy!
    shift(ana, today - 2, approval_status: "denied")
    shift(ana, today + 1, entry_method: "manual", approval_status: "pending")

    expect(team.fetch("Ana")).to include("last_day_worked_on" => (today - 70).iso8601, "no_recent_hours" => true)
  end

  it "lists people from the 61st day, and by the day they were added when they have no hours" do
    shift(person("Sixty"), today - 60)
    shift(person("SixtyOne"), today - 61)
    noon = ActiveSupport::TimeZone["Pacific/Guam"].local(today.year, today.month, today.day, 12)
    person("AddedSixty", added: noon - 60.days)
    person("AddedSixtyOne", added: noon - 61.days)

    expect(team.select { |_name, row| row["no_recent_hours"] }.keys).to contain_exactly("SixtyOne", "AddedSixtyOne")
  end

  it "changes the day at midnight in Guam, not UTC" do
    ana = person("Ana", added: Time.utc(2026, 1, 1))
    shift(ana, Date.new(2026, 10, 2))
    # Added at 00:30 on Oct 2 in Guam, still Oct 1 in UTC.
    new_hire = person("Ben", added: Time.utc(2026, 10, 1, 14, 30))
    admin

    # 60 days after Oct 2 is Dec 1; Dec 2 starts in Guam at 14:00 UTC on Dec 1.
    travel_to(Time.utc(2026, 12, 1, 13, 59)) do
      expect([ ana, new_hire ].map { |user| shown(user)["no_recent_hours"] }).to eq([ false, false ])
    end
    travel_to(Time.utc(2026, 12, 1, 14, 0)) do
      expect([ ana, new_hire ].map { |user| shown(user)["no_recent_hours"] }).to eq([ true, true ])
    end
  end

  it "leaves out people who don't use the clock and people already ended" do
    salaried = create(:user, first_name: "Salaried", time_tracking_enabled: false, created_at: 1.year.ago)
    shift(salaried, today - 90)
    ended = person("Ended")
    shift(ended, today - 90)
    ended.update_columns(is_active: false, terminated_at: Time.current, termination_effective_on: today)

    expect(team.values_at("Salaried", "Ended")).to all(include("last_day_worked_on" => (today - 90).iso8601, "no_recent_hours" => false))
  end

  it "refuses managers and employees" do
    shift(ana = person("Ana"), today - 90)
    [ create(:user, :manager), create(:user, :employee) ].each do |viewer|
      [ "/api/v1/admin/users", "/api/v1/admin/users/#{ana.id}" ].each do |path|
        get path, headers: headers_for(viewer)
        expect(response).to have_http_status(:forbidden)
        expect(response.body).not_to include("last_day_worked_on")
      end
    end
  end

  it "reads every last day in one query, however many people are listed" do
    reads = lambda do
      sql = []
      recorder = ->(*, payload) { sql << payload[:sql] if payload[:sql].match?(/MAX\("time_entries"\."work_date"\)/) }
      ActiveSupport::Notifications.subscribed(recorder, "sql.active_record") { team }
      sql.size
    end
    shift(person("First"), today - 1)
    expect(reads.call).to eq(1)
    6.times { |index| shift(person("Person#{index}"), today - index) }
    expect(reads.call).to eq(1)
  end

  it "keeps people added at the same moment in one order" do
    added = 3.days.ago
    people = 4.times.map { |index| person("Same#{index}", added: added) }

    expect(team.values.map { |row| row["id"] } & people.map(&:id)).to eq(people.map(&:id).reverse)
  end

  it "shuts an ended person out of sign-in, the clock, the kiosk and the public team page" do
    category = create(:time_category)
    worker = create(:user, first_name: "Ana", last_name: "Reyes", time_tracking_enabled: true, kiosk_enabled: true,
      kiosk_pin: "482915", public_team_enabled: true, staff_title: "Instructor")
    worker.assigned_time_categories << category
    kiosk_token = AireKioskToken.issue_for(worker)
    device = AireKioskAccessToken.issue_for(admin)
    get "/api/v1/team_members"
    expect(response.parsed_body["team_members"].map { |row| row["id"] }).to include(worker.id)

    post "/api/v1/admin/users/#{worker.id}/terminate", headers: headers,
      params: { effective_on: today.iso8601, admin_edit_version: worker.admin_edit_version, confirm_name: worker.full_name }
    expect(response).to have_http_status(:ok)

    get "/api/v1/auth/me", headers: headers_for(worker)
    expect(response).to have_http_status(:forbidden)
    post "/api/v1/time_entries/clock_in", params: { time_category_id: category.id }, headers: headers_for(worker)
    expect(response).to have_http_status(:forbidden)
    post "/api/v1/aire/kiosk/verify", params: { pin: "482915", kiosk_access_token: device }
    expect(response).to have_http_status(:unprocessable_entity)
    # A PIN session opened just before they were ended.
    post "/api/v1/aire/kiosk/clock_in", params: { kiosk_access_token: device, kiosk_token: kiosk_token, time_category_id: category.id }
    expect(response.parsed_body["code"]).to eq("kiosk_employee_session_refused")
    expect(worker.time_entries).to be_empty
    get "/api/v1/team_members"
    expect(response.parsed_body["team_members"].map { |row| row["id"] }).not_to include(worker.id)
  end
end
