# frozen_string_literal: true

# The last day each person worked, and who may have stopped, for the Team page.
#
# A day counts however its time got here: the kiosk, the phone, or hours typed
# in by hand, still waiting or approved. Denied time doesn't count, deleted
# time is gone, and a shift dated ahead of today in Guam hasn't happened yet.
class LastDayWorked
  NO_HOURS_DAYS = 60

  class << self
    # { user_id => Date } in one query. People with no hours are left out.
    def dates(users)
      TimeEntry.where(user_id: users.map(&:id), work_date: ..today)
               .where("approval_status IS DISTINCT FROM 'denied'")
               .group(:user_id).maximum(:work_date)
    end

    # Active, uses the clock, and more than NO_HOURS_DAYS days since the last
    # day worked. Someone with no hours goes by the Guam day they were added.
    def no_recent_hours?(user, last_day)
      return false unless user.is_active? && user.time_tracking_enabled?

      (last_day || guam_date(user.created_at)) < today - NO_HOURS_DAYS
    end

    private

    def today = BusinessDate.today

    def guam_date(time) = time.in_time_zone(TimeClockService::BUSINESS_TIMEZONE).to_date
  end
end
