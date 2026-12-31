# frozen_string_literal: true

# Use a dedicated, empty loopback PostgreSQL database. See backend/README.md.
abort "This seed requires Rails test mode outside staging." unless Rails.env.test? && ENV["DEPLOYMENT_ENV"].blank?

database = ActiveRecord::Base.connection_db_config
unless ENV["TEST_DATABASE_URL"].present? &&
       database.database.match?(/\Aaire_portfolio_demo_[a-z0-9_]+\z/) &&
       %w[127.0.0.1 ::1].include?(database.configuration_hash[:host])
  abort "Set TEST_DATABASE_URL to a loopback PostgreSQL database named aire_portfolio_demo_<suffix>."
end

guam = ActiveSupport::TimeZone["Guam"]
today = guam.today
week_start = today.beginning_of_week(:sunday) - 7.days
local_time = ->(date, hour, minute = 0) { guam.local(date.year, date.month, date.day, hour, minute) }

ApplicationRecord.transaction do
  # Refuse a second run and avoid seeding into a database in use by another task.
  ActiveRecord::Base.connection.execute("LOCK TABLE users IN SHARE ROW EXCLUSIVE MODE")
  if [ User, TimeCategory, TimeEntry, Schedule, Setting ].any?(&:exists?)
    abort "This seed requires a fresh schema with no application data."
  end

  Setting.set("clock_in_location_name", "Demo Hangar")
  Setting.set("schedules_enabled", "true")

  dispatch = TimeCategory.create!(key: "demo_dispatch", name: "Dispatch / Operations", hourly_rate_cents: 2800)
  ground = TimeCategory.create!(key: "demo_ground", name: "Ground School", hourly_rate_cents: 3900)
  maintenance = TimeCategory.create!(key: "demo_maintenance", name: "Aircraft Maintenance", hourly_rate_cents: 4200)
  flight = TimeCategory.create!(key: "demo_flight", name: "Flight Instruction", hourly_rate_cents: 5400)

  make_staff = lambda do |name, role, categories: [], group: nil, pin: nil|
    user = User.create!(
      first_name: name,
      last_name: "Demo",
      email: "#{name.downcase}@aire.example.test",
      clerk_id: "portfolio_demo_#{name.downcase}",
      role: role,
      profile_source: "clerk",
      personal_access_enabled: true,
      time_tracking_enabled: categories.any?,
      kiosk_enabled: categories.any?,
      kiosk_pin: pin,
      approval_group: group
    )
    user.assigned_time_categories = categories
    user
  end

  admin = make_staff.call("Casey", "admin")
  manager = make_staff.call("Morgan", "manager")
  staff = [
    [ make_staff.call("Avery", "employee", categories: [ dispatch ], group: "ops_maintenance", pin: "6021"), dispatch ],
    [ make_staff.call("Maria", "employee", categories: [ dispatch, maintenance ], group: "ops_maintenance", pin: "6022"), dispatch ],
    [ make_staff.call("Juno", "employee", categories: [ maintenance ], group: "ops_maintenance", pin: "6023"), maintenance ],
    [ make_staff.call("Orrin", "employee", categories: [ flight, ground ], group: "cfi", pin: "6024"), flight ],
    [ make_staff.call("Wren", "employee", categories: [ ground, flight ], group: "cfi", pin: "6025"), ground ]
  ]

  staff.each_with_index do |(user, category), staff_index|
    (1..5).each do |weekday|
      date = week_start + weekday
      starts_at = local_time.call(date, 8 + staff_index % 2, 15)
      ends_at = starts_at + (360 + ((staff_index + weekday) % 5) * 30).minutes
      missed_clock_out = user.first_name == "Juno" && weekday == 5
      manual_review = user.first_name == "Orrin" && weekday == 5
      manual = manual_review || category.in?([ flight, ground ])

      TimeEntry.create!(
        user: user,
        time_category: category,
        work_date: date,
        status: missed_clock_out ? "clocked_in" : "completed",
        entry_method: manual ? "manual" : "clock",
        clock_source: manual ? nil : (staff_index.even? ? "kiosk" : "mobile"),
        start_time: starts_at,
        end_time: missed_clock_out ? nil : ends_at,
        clock_in_at: manual ? nil : starts_at,
        clock_out_at: manual || missed_clock_out ? nil : ends_at,
        break_minutes: !manual && !missed_clock_out ? 30 : 0,
        approval_status: manual_review || missed_clock_out ? "pending" : "approved",
        approved_by: manual_review || missed_clock_out ? nil : manager,
        approved_at: manual_review || missed_clock_out ? nil : ends_at + 1.hour,
        description: manual_review ? "Added flight instruction after wrapping up the afternoon lesson." : nil
      )
    end
  end

  staff.first(2).each do |user, _category|
    Schedule.create!(
      user: user,
      created_by: manager,
      work_date: today,
      start_time: "08:15",
      end_time: "16:45"
    )
  end

  puts "Created #{User.count} fictional accounts and #{TimeEntry.count} shifts for the week of #{week_start}."
  puts "Rails test user IDs: admin=#{admin.id}, manager=#{manager.id}, mobile=#{staff[1].first.id}"
end
