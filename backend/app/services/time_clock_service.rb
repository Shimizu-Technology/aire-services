# frozen_string_literal: true

class TimeClockService
  BUSINESS_TIMEZONE = "Guam"
  PUNCH_LOCK_TIMEOUT = "2s"

  class ClockError < StandardError; end
  class AuthorizationError < StandardError; end

  OWN_TIME_REVIEW_MESSAGE = "Another approver needs to review your own time".freeze
  OWN_CLOCK_OVERRIDE_MESSAGE = "Another approver needs to override your own clock".freeze
  UNSCHEDULED_NOTE = "Clocked in without a schedule".freeze
  SUPERVISOR_OWN_TIME_NOTE = "Supervisor's own time".freeze
  # Punches an employee makes themselves. A supervisor clocking someone in or
  # out is recorded as clock_source "admin" or admin_override.
  SELF_SERVICE_CLOCK_SOURCES = %w[kiosk mobile].freeze
  # Consecutive segments (category switches) closer than this are one shift.
  SESSION_GAP_SECONDS = 5
  MAX_SHIFT_SEGMENTS = 50

  class << self
    # ── Clock In ──
    def clock_in(user:, admin_override_by: nil, time_category_id: nil, clock_source: nil, location: nil)
      ensure_clock_override_allowed!(user, admin_override_by)
      entry = nil
      clock_write_transaction do
        # Termination uses the same row lock. Whichever operation wins must be
        # visible before the other can decide whether a live shift is allowed.
        with_clock_in_user_lock(user) do
          raise ClockError, "Time tracking is not enabled for an inactive employee" unless user.is_active?
          raise ClockError, "Time tracking is not enabled for this person" unless user.time_tracking_enabled?
          raise ClockError, "You are already clocked in" if active_entry_for(user)

          now = Time.current
          guam_now = now.in_time_zone(business_timezone)
          today = guam_now.to_date
          Payroll::PeriodOwnershipFence.require_work_date_writable!(work_date: today)
          validate_clock_in_location!(user: user, location: location, admin_override_by: admin_override_by, clock_source: clock_source)

          schedule = Schedule.for_user(user.id).for_date(today).order(created_at: :desc).first
          schedule_required = Setting.get("schedule_required_for_clock_in") == "true"
          if schedule_required && !schedule && !admin_override_by
            raise ClockError, "No shift scheduled for today. Contact your manager if you need to work today."
          end
          validate_clock_in_time(now, schedule) if schedule && !admin_override_by

          selected_time_category = nil
          if time_category_id.present?
            selected_time_category = TimeCategory.active.find_by(id: time_category_id)
            raise ClockError, "Selected work category is invalid or inactive" unless selected_time_category
          else
            assigned_categories = user.assigned_time_categories.active.limit(2).to_a
            selected_time_category = assigned_categories.first if assigned_categories.one?
          end
          validate_time_category_assignment!(user, selected_time_category, admin_override_by: admin_override_by)

          entry = TimeEntry.new(
            user: user,
            work_date: today,
            start_time: guam_now,
            clock_in_at: now,
            entry_method: "clock",
            status: "clocked_in",
            hours: 0,
            schedule: schedule,
            time_category: selected_time_category,
            clock_source: clock_source,
            admin_override: admin_override_by.present?,
            approval_status: nil,
            approval_note: unscheduled_approval_note_for(schedule: schedule),
            attendance_status: schedule ? calculate_attendance_status(now, schedule) : nil
          )
          entry.save!
          record_time_event!("time_entry.clocked_in", entry, user: user, actor: admin_override_by, source: clock_source)
        end
      end
      broadcast_time_clock_update("clock_in", user)
      entry
    rescue ActiveRecord::RecordNotUnique
      raise ClockError, "You are already clocked in"
    end

    # ── Clock Out ──
    def clock_out(user:, admin_override_by: nil, corrected_end_time: nil, description: nil)
      ensure_clock_override_allowed!(user, admin_override_by)
      entry = active_entry_for(user)
      raise ClockError, "Not currently clocked in" unless entry

      now = Time.current
      parsed = corrected_end_time.present? ? parse_corrected_stop!(entry, corrected_end_time, now) : nil
      reject_short_segment!(entry, attempted_at: parsed || now)
      clock_write_transaction do
        Payroll::PeriodOwnershipFence.require_work_dates_writable!(work_dates: [ entry.work_date ])
        guam_now = now.in_time_zone(business_timezone)
        effective_end = parsed || now
        # A correction can precede a recorded break, or fall inside one.
        entry.time_entry_breaks.each do |pause|
          if pause.start_time >= effective_end
            pause.destroy!
          elsif pause.end_time.nil? || pause.end_time > effective_end
            pause.close!(effective_end)
          end
        end
        entry.time_entry_breaks.reset

        if parsed
          entry.employee_corrected_clock_out = true unless admin_override_by
          entry.end_time = parsed
          entry.clock_out_at = now
          entry.approval_status = "pending"
          entry.approval_note = build_approval_note(entry.approval_note, "Employee corrected clock-out time to #{parsed.strftime('%I:%M %p')}")
          apply_clock_approval_policy!(entry)
        else
          entry.end_time = guam_now
          entry.clock_out_at = now
          apply_clock_approval_policy!(entry)
        end

        entry.description = description if description.present?
        auto_assigned_category = ensure_active_entry_has_category!(entry)
        entry.status = "completed"
        entry.break_minutes = entry.total_break_minutes
        entry.calculate_hours_from_times
        entry.overtime_status = check_overtime_status(user, entry)
        entry.admin_override = true if admin_override_by.present?

        entry.save!
        if auto_assigned_category
          record_time_event!(
            "time_entry.category_auto_assigned",
            entry,
            user: user,
            actor: admin_override_by,
            source: entry.clock_source,
            metadata: {
              previous_time_category_id: nil,
              assigned_time_category_id: auto_assigned_category.id,
              trigger_action: "time_entry.clocked_out"
            }
          )
        end
        record_time_event!("time_entry.clocked_out", entry, user: user, actor: admin_override_by, source: entry.clock_source)
        auto_approve_ordinary_shift(entry)
      end

      broadcast_time_clock_update("clock_out", user)
      entry
    end

    # ── Start Break ──
    def start_break(user:, admin_override_by: nil)
      ensure_clock_override_allowed!(user, admin_override_by)
      entry = active_entry_for(user)
      raise ClockError, "You are not currently clocked in" unless entry
      raise ClockError, "You are already on a break" if entry.status == "on_break"

      clock_write_transaction do
        Payroll::PeriodOwnershipFence.require_work_dates_writable!(work_dates: [ entry.work_date ])
        now = Time.current
        entry.time_entry_breaks.create!(start_time: now)
        entry.admin_override = true if admin_override_by.present?
        entry.update!(status: "on_break")
        record_time_event!("time_entry.break_started", entry, user: user, actor: admin_override_by, source: entry.clock_source)
      end

      broadcast_time_clock_update("start_break", user)
      entry
    rescue ActiveRecord::RecordNotUnique
      raise ClockError, "You are already on a break"
    end

    # ── End Break ──
    def end_break(user:, admin_override_by: nil)
      ensure_clock_override_allowed!(user, admin_override_by)
      entry = active_entry_for(user)
      raise ClockError, "You are not currently clocked in" unless entry
      raise ClockError, "You are not currently on a break" unless entry.status == "on_break"

      active_break = entry.active_break
      raise ClockError, "No active break found" unless active_break

      clock_write_transaction do
        Payroll::PeriodOwnershipFence.require_work_dates_writable!(work_dates: [ entry.work_date ])
        active_break.close!
        entry.admin_override = true if admin_override_by.present?
        entry.update!(status: "clocked_in")
        record_time_event!("time_entry.break_ended", entry, user: user, actor: admin_override_by, source: entry.clock_source)
      end

      broadcast_time_clock_update("end_break", user)
      entry
    end

    # ── Switch Category ──
    def switch_category(user:, time_category_id:, admin_override_by: nil, clock_source: nil)
      ensure_clock_override_allowed!(user, admin_override_by)
      entry = active_entry_for(user)
      raise ClockError, "Not currently clocked in" unless entry

      new_category = TimeCategory.active.find_by(id: time_category_id)
      raise ClockError, "Selected work category is invalid or inactive" unless new_category
      validate_time_category_assignment!(user, new_category, admin_override_by: admin_override_by)

      if entry.time_category_id == new_category.id
        raise ClockError, "Already tracking time under #{new_category.name}"
      end

      reject_short_segment!(entry)
      now = Time.current
      guam_now = now.in_time_zone(business_timezone)
      today = guam_now.to_date
      resolved_source = clock_source || entry.clock_source

      new_entry = nil

      clock_write_transaction do
        Payroll::PeriodOwnershipFence.require_work_dates_writable!(work_dates: [ entry.work_date, today ])
        previous_time_category_id = entry.time_category_id

        if entry.status == "on_break"
          active_brk = entry.active_break
          active_brk&.close!(now)
        end

        # Legacy active entries may predate mandatory work categories. The
        # selected switch target is the only honest category available for the
        # segment, so use it to remediate that segment before closing it.
        entry.time_category = new_category if entry.time_category_id.nil?
        entry.end_time = guam_now
        entry.clock_out_at = now
        entry.status = "completed"
        entry.break_minutes = entry.total_break_minutes
        entry.calculate_hours_from_times
        entry.overtime_status = check_overtime_status(user, entry)
        entry.admin_override = true if admin_override_by.present?
        apply_clock_approval_policy!(entry)
        entry.save!

        new_entry = TimeEntry.create!(
          user: user,
          work_date: today,
          start_time: guam_now,
          clock_in_at: now,
          entry_method: "clock",
          status: "clocked_in",
          hours: 0,
          schedule: entry.schedule,
          time_category: new_category,
          clock_source: resolved_source,
          admin_override: admin_override_by.present?,
          approval_status: nil,
          approval_note: unscheduled_approval_note_for(schedule: entry.schedule),
          attendance_status: entry.attendance_status
        )
        record_time_event!(
          "time_entry.category_switched",
          new_entry,
          user: user,
          actor: admin_override_by,
          source: resolved_source,
          metadata: { previous_entry_id: entry.id, previous_time_category_id: previous_time_category_id }
        )
        # The shift is still open: the closed segment waits for the final
        # clock-out, which judges and approves the whole shift together.
      end

      broadcast_time_clock_update("switch_category", user)
      new_entry
    end

    def parse_corrected_stop!(entry, value, now)
      parsed = ActiveSupport::TimeZone[business_timezone].parse(value.to_s)
      start = entry.clock_in_at || entry.start_time
      unless parsed && parsed > start && parsed <= now && parsed - start <= 12.hours &&
             parsed.to_date == start.in_time_zone(business_timezone).to_date
        raise ClockError, "Pick a time after clock-in on the clock-in day and before now, within 12 hours of clock-in. Ask a manager to fix an overnight or longer shift."
      end
      parsed
    rescue ArgumentError, TypeError
      raise ClockError, "Invalid corrected time format"
    end

    def reject_short_segment!(entry, attempted_at: Time.current)
      original_start = shift_segments(entry).first.clock_in_at
      return unless original_start && attempted_at - original_start < 60

      record_time_event!("time_entry.clock_out_refused", entry, user: entry.user, actor: nil, source: entry.clock_source,
                         metadata: { attempted_at: attempted_at.iso8601, reason: "shift_under_one_minute" })
      raise ClockError, "That was less than a minute, so no shift was saved. You are still clocked in; wait a minute before clocking out or switching work."
    end

    # ── Current Status ──
    # Optimized: loads all today's clock entries + associations in ONE eager_load
    # query (single SQL LEFT JOIN), then derives active entry and session chain
    # in Ruby — total: 3 DB queries (settings preload + entries + schedule).
    def current_status(user:)
      today = Time.current.in_time_zone(business_timezone).to_date

      active_entry = active_entry_for(user)
      entries_scope = user.time_entries.where(work_date: today, entry_method: "clock")
      entries_scope = entries_scope.or(user.time_entries.where(id: active_entry.id)) if active_entry

      todays_entries = entries_scope
        .eager_load(:time_entry_breaks, :time_category)
        .order(:clock_in_at)
        .to_a

      entry = if active_entry
        todays_entries.find { |e| e.id == active_entry.id }
      else
        todays_entries.select { |e| %w[clocked_in on_break].include?(e.status) }.last
      end
      schedule = Schedule.for_user(user.id).for_date(today).order(created_at: :desc).first
      clock_in_info = can_clock_in_info(user, schedule, existing_entry: entry)

      active_break_record = entry&.time_entry_breaks&.detect(&:active?)
      breaks_list = if entry
        entry.time_entry_breaks.sort_by(&:start_time).map { |b|
          { start_time: b.start_time, end_time: b.end_time, duration_minutes: b.duration_minutes, active: b.active? }
        }
      else
        []
      end

      session = session_data_from_loaded(todays_entries, entry)

      {
        clocked_in: entry.present?,
        status: entry&.status,
        entry_id: entry&.id,
        clock_in_at: entry&.clock_in_at,
        elapsed_minutes: entry ? ((Time.current - entry.clock_in_at) / 60).round : nil,
        break_minutes: entry ? entry.time_entry_breaks.sum { |b| b.duration_minutes || 0 } : 0,
        active_break: active_break_record.present?,
        active_break_started_at: active_break_record&.start_time,
        breaks: breaks_list,
        session: session,
        is_admin: user.administrator?,
        can_override_clock: user.can_manage_team_time? && user.can_review_own_time?,
        clock_source: entry&.clock_source,
        time_category: entry&.time_category ? {
          id: entry.time_category.id,
          key: entry.time_category.key,
          name: entry.time_category.name
        } : nil,
        schedule: schedule ? {
          id: schedule.id,
          start_time: schedule.formatted_start_time,
          end_time: schedule.formatted_end_time,
          hours: schedule.hours
        } : nil,
        schedule_required_for_clock_in: Setting.get("schedule_required_for_clock_in") == "true",
        time_tracking_enabled: user.time_tracking_enabled?,
        review_alerts: review_alerts(user, today),
        clock_in_location_required: location_policy[:enabled],
        clock_in_location_name: location_policy[:name],
        clock_in_location_radius_meters: location_policy[:radius_meters],
        can_clock_in: clock_in_info[:allowed],
        clock_in_blocked_reason: clock_in_info[:reason],
        minutes_until: clock_in_info[:minutes_until]
      }
    end

    # ── Admin: Approve Entry ──
    # A batch caller that already holds the employee and entry row locks, and
    # loaded the entry under them, passes already_locked: true to skip the
    # re-lock and reload. payroll_cases: false skips the settlement-case
    # lookup when the caller already knows the entry has none.
    def approve_entry(entry:, approved_by:, note: nil, audit_metadata: {}, already_locked: false, payroll_cases: true)
      raise AuthorizationError, "Only managers and admins can approve entries" unless approved_by.can_approve_time?
      ensure_review_allowed!(entry, approved_by)
      raise ClockError, "Choose a work category before approving this time entry" unless entry.time_category_id.present?

      with_entry_lock(entry, already_locked) do
        Payroll::PeriodOwnershipFence.require_work_date_writable!(work_date: entry.work_date)
        raise ClockError, TimeEntry::ADMINISTRATOR_CORRECTION_NOTE if entry.needs_administrator_correction?
        raise ClockError, "Entry is not pending approval" unless entry.pending_approval?

        attrs = {
          original_employee_change: nil,
          approval_status: "approved",
          approved_by: approved_by,
          approved_at: Time.current,
          approval_note: note
        }

        if entry.status == "completed" && entry.overtime_status.in?([ nil, "none" ])
          attrs[:overtime_status] = check_overtime_status(entry.user, entry)
        end

        entry.update!(attrs)
        record_review_event!("time_entry.approved", entry, approved_by, note, metadata: audit_metadata)
        record_payroll_case_approval_event!(entry, approved_by, "approved", note) if payroll_cases
      end
      entry
    end

    # ── Admin: Deny Entry ──
    # Note: approved_by/approved_at store the acting admin for both approvals
    # and denials. The approval_status field distinguishes the action taken.
    def deny_entry(entry:, denied_by:, note: nil)
      raise AuthorizationError, "Only managers and admins can deny entries" unless denied_by.can_approve_time?
      ensure_review_allowed!(entry, denied_by)
      raise ClockError, "A denial reason is required" if note.to_s.strip.blank?

      entry.with_lock do
        Payroll::PeriodOwnershipFence.require_work_date_writable!(work_date: entry.work_date)
        raise ClockError, "Entry is not pending approval" unless entry.pending_approval?

        close_overtime = entry.overtime_status == "pending"
        attrs = {
          original_employee_change: nil,
          approval_status: "denied",
          approved_by: denied_by,
          approved_at: Time.current,
          approval_note: note
        }
        # The TimeEntry save callback reconciles this employee's affected weeks.
        entry.update!(attrs)
        # Apply the explicit overtime decision after reconciliation, which may
        # otherwise clear its review fields. Both saves share the entry lock.
        if close_overtime
          entry.update!(
            overtime_status: "denied",
            overtime_approved_by: denied_by,
            overtime_approved_at: Time.current,
            overtime_note: note
          )
        end
        record_review_event!("time_entry.denied", entry, denied_by, note, outcome: "denied")
        record_payroll_case_approval_event!(entry, denied_by, "denied", note)
        if close_overtime
          record_review_event!("time_entry.overtime_denied", entry, denied_by, note, outcome: "denied")
          record_payroll_case_approval_event!(entry, denied_by, "denied", note, approval_kind: "overtime")
        end
      end
      entry
    end

    # ── Admin: Approve Overtime ──
    # Takes the same already_locked and payroll_cases options as approve_entry.
    def approve_overtime(entry:, approved_by:, note: nil, audit_metadata: {}, already_locked: false, payroll_cases: true)
      raise AuthorizationError, "Only managers and admins can approve overtime" unless approved_by.can_approve_time?
      ensure_review_allowed!(entry, approved_by)
      raise ClockError, "Choose a work category before approving this time entry" unless entry.time_category_id.present?

      with_entry_lock(entry, already_locked) do
        Payroll::PeriodOwnershipFence.require_work_date_writable!(work_date: entry.work_date)
        raise ClockError, TimeEntry::ADMINISTRATOR_CORRECTION_NOTE if entry.needs_administrator_correction?
        if entry.allocation_contract_version.nil?
          Payroll::AffectedOvertimeReview.around(entry, force: true) { nil }
        end
        raise ClockError, "Entry does not have pending overtime" unless entry.overtime_status == "pending"

        allocation = Payroll::AffectedOvertimeReview.allocation_for(entry)
        if allocation.nil? || allocation[:hold_reason]
          raise ClockError, "Confirm worked time and overnight break placement before approving overtime"
        end
        entry.update!(
          allocation_contract_version: Payroll::WeeklyOvertimeAllocator::CONTRACT_VERSION,
          overtime_allocation_signature: Payroll::AffectedOvertimeReview.signature(entry, allocation),
          overtime_status: "approved",
          overtime_approved_by: approved_by,
          overtime_approved_at: Time.current,
          overtime_note: note
        )
        record_review_event!("time_entry.overtime_approved", entry, approved_by, note, metadata: audit_metadata)
        record_payroll_case_approval_event!(entry, approved_by, "approved", note, approval_kind: "overtime") if payroll_cases
      end
      entry
    end

    # ── Admin: Deny Overtime ──
    def deny_overtime(entry:, denied_by:, note: nil)
      raise AuthorizationError, "Only managers and admins can deny overtime" unless denied_by.can_approve_time?
      ensure_review_allowed!(entry, denied_by)
      raise ClockError, "An overtime denial reason is required" if note.to_s.strip.blank?

      entry.with_lock do
        Payroll::PeriodOwnershipFence.require_work_date_writable!(work_date: entry.work_date)
        raise ClockError, "Entry does not have pending overtime" unless entry.overtime_status == "pending"

        entry.update!(
          overtime_status: "denied",
          overtime_approved_by: denied_by,
          overtime_approved_at: Time.current,
          overtime_note: note
        )
        record_review_event!("time_entry.overtime_denied", entry, denied_by, note, outcome: "denied")
        record_payroll_case_approval_event!(entry, denied_by, "denied", note, approval_kind: "overtime")
      end
      entry
    end

    # ── Helpers ──

    def with_entry_lock(entry, already_locked, &block)
      return block.call if already_locked

      TimeEntry.transaction do
        User.lock_employees!([ entry.user_id ])
        entry.with_lock(&block)
      end
    end

    def clock_write_transaction(&block)
      ActiveRecord::Base.transaction do
        quoted_timeout = ActiveRecord::Base.connection.quote(PUNCH_LOCK_TIMEOUT)
        ActiveRecord::Base.connection.execute("SET LOCAL lock_timeout = #{quoted_timeout}")
        block.call
      end
    rescue ActiveRecord::LockWaitTimeout
      raise ClockError, "Your time is being updated right now. Nothing was saved. Please try this clock action again in a few seconds."
    end

    def with_clock_in_user_lock(user)
      if user.administrator?
        User.with_admin_access_lock do
          user.lock_employee!
          yield
        end
      else
        user.lock_employee!
        yield
      end
    end

    def active_entry_for(user)
      TimeEntry.clocked_in.for_user(user).order(created_at: :desc).first
    end

    def flag_stale_entries(threshold_hours: 12)
      cutoff = threshold_hours.hours.ago
      stale = TimeEntry.clocked_in.where("clock_in_at < ?", cutoff)
      count = stale.count

      stale.find_each do |entry|
        begin
          clock_write_transaction do
            next if Payroll::PeriodOwnershipFence.work_date_fenced?(work_date: entry.work_date)

            if entry.status == "on_break"
              entry.active_break&.close!
            end

            guam_now = Time.current.in_time_zone(business_timezone)
            entry.end_time = guam_now
            entry.clock_out_at = Time.current
            auto_assigned_category = ensure_active_entry_has_category!(entry)
            entry.calculate_hours_from_times
            entry.update!(
              end_time: entry.end_time,
              clock_out_at: entry.clock_out_at,
              hours: entry.hours,
              status: "completed",
              break_minutes: entry.total_break_minutes,
              admin_override: true,
              approval_status: "pending",
              approval_note: build_approval_note(entry.approval_note, "Auto-closed: clocked in for over #{threshold_hours} hours without clocking out")
            )

            if auto_assigned_category
              AuditLog.record!(
                auditable: entry,
                action: "time_entry.category_auto_assigned",
                actor: nil,
                actor_kind: "system",
                source: "system",
                event_category: "time_tracking",
                metadata: {
                  previous_time_category_id: nil,
                  assigned_time_category_id: auto_assigned_category.id,
                  trigger_action: "time_entry.auto_closed"
                }
              )
            end

            AuditLog.record!(
              auditable: entry,
              action: "time_entry.auto_closed",
              actor: nil,
              actor_kind: "system",
              source: "system",
              event_category: "time_tracking",
              metadata: { threshold_hours: threshold_hours, employee: entry.user&.full_name }
            )
          end
        rescue StandardError => e
          Rails.logger.error("Failed to auto-close stale entry #{entry.id}: #{e.message}")
        end
      end

      count
    end

    def hours_today(user, date = BusinessDate.today)
      payable_hours_between(user, date, date)
    end

    def hours_this_week(user, date = BusinessDate.today)
      payable_hours_between(user, date.beginning_of_week(:sunday), date.end_of_week(:sunday))
    end

    def payable_hours_between(user, first, last)
      entries = TimeEntry.countable.for_user(user).where(work_date: (first - 1)..last).includes(:time_entry_breaks).to_a
      allocations = Payroll::WeeklyOvertimeAllocator.call(entries)
      Payroll::PayableSegmentView.expand(entries, allocations).select { |entry| entry.work_date.between?(first, last) }.sum(&:hours).to_f
    end

    def record_time_event!(action, entry, user:, actor:, source:, metadata: {})
      effective_actor = actor || Current.user || user
      AuditLog.record!(
        action: action,
        auditable: entry,
        actor: effective_actor,
        event_category: "time_tracking",
        source: source == "kiosk" ? "kiosk" : (effective_actor&.supervisor? ? "admin" : "web"),
        metadata: {
          employee_id: user.id,
          employee_name: user.full_name,
          work_date: entry.work_date&.iso8601,
          time_category_id: entry.time_category_id,
          admin_override: actor.present?
        }.merge(metadata)
      )
    end

    def record_review_event!(action, entry, actor, note, outcome: "succeeded", metadata: {})
      AuditLog.record!(
        action: action,
        auditable: entry,
        actor: actor,
        event_category: "approvals",
        source: "admin",
        outcome: outcome,
        metadata: {
          employee_id: entry.user_id,
          employee_name: entry.user&.full_name,
          work_date: entry.work_date&.iso8601,
          review_note: note.to_s.strip.presence
        }.compact.merge(metadata)
      )
    end

    def record_payroll_case_approval_event!(entry, actor, decision, note, approval_kind: "time_entry")
      PayrollSettlementCase.active.where(source_time_entry_id: entry.id).find_each do |settlement_case|
        settlement_case.payroll_settlement_case_events.create!(
          event_id: SecureRandom.uuid,
          actor: actor,
          actor_payroll_integration_uuid: actor.payroll_integration_uuid,
          event_type: "approval_changed",
          from_status: settlement_case.status,
          to_status: settlement_case.status,
          occurred_at: Time.current,
          metadata: { approval_kind: approval_kind, decision: decision, note: note.to_s.strip.presence }.compact
        )
      end
    end

    # Evaluates whether an entry triggers overtime thresholds. When including the
    # in-memory entry, its persisted row is excluded before the current hours are
    # added so both new and edited entries are counted exactly once.
    def check_overtime_status(user, entry, include_entry_hours: true)
      context = TimeEntry.countable.for_user(user).where(work_date: (entry.work_date.beginning_of_week(:sunday) - 1)..(entry.work_date.end_of_week(:sunday) + 7)).includes(:time_entry_breaks)
      context = context.where.not(id: entry.id) if include_entry_hours && entry.persisted?
      entries = context.to_a
      entries << entry if include_entry_hours
      split = Payroll::WeeklyOvertimeAllocator.call(entries).fetch(entry.id, {})
      split.fetch(:overtime_hours, 0).positive? ? "pending" : "none"
    end

    # Informational alerts are separate from payable overtime and approvals.
    def review_alerts(user, date = Time.current.in_time_zone(business_timezone).to_date)
      {
        daily_threshold_exceeded: hours_today(user, date) > Setting.get("overtime_daily_threshold_hours").to_f,
        weekly_threshold_exceeded: hours_this_week(user, date) > Setting.get("overtime_weekly_threshold_hours").to_f
      }
    end

    # "Auto-approve ordinary shifts": why a completed clock entry's shift is
    # not ordinary. An empty list means it is. A category switch splits one
    # shift into segments; the rules judge the whole shift, so every segment
    # gets the same answer. Each exception keeps the whole shift in the
    # approval queue exactly as it would be without the setting.
    def ordinary_shift_exceptions(entry)
      shift_exceptions(entry, shift_segments(entry))
    end

    # True when a shift has more segments than shift_segments returns.
    def shift_segments_truncated?(segments)
      return false if segments.size < MAX_SHIFT_SEGMENTS

      adjacent_segment(segments.first, segments, :previous).present? || adjacent_segment(segments.last, segments, :following).present?
    end

    private

    # The rules live in Approvals::ReviewClassifier so the Approvals inbox's
    # "ordinary" means the same thing.
    def shift_exceptions(entry, segments)
      Approvals::ReviewClassifier.auto_approve_exceptions(entry, segments)
    end

    def unscheduled_approval_note_for(schedule:)
      UNSCHEDULED_NOTE if schedule.nil?
    end

    # Unscheduled clock time waits for approval. A supervisor's own clock time
    # always does, scheduled or not; whether they may approve it themselves is
    # User#can_review_own_time? ("Managers can approve their own time").
    def apply_clock_approval_policy!(entry)
      if entry.schedule.nil?
        entry.approval_status = "pending"
        entry.approval_note = build_approval_note(entry.approval_note, UNSCHEDULED_NOTE)
      end
      return unless entry.user.supervisor?

      entry.approval_status = "pending"
      entry.approval_note = build_approval_note(entry.approval_note, SUPERVISOR_OWN_TIME_NOTE)
    end

    # Runs at the final clock-out. Approves every segment of the shift or
    # none. A failure here must never undo the punch: it rolls back only its
    # own savepoint, is reported, and the shift stays in the queue.
    def auto_approve_ordinary_shift(entry)
      # Cheap gates first: with the setting off nothing else is queried.
      return unless Setting.auto_approve_ordinary_shifts? && entry.user.employee?

      ActiveRecord::Base.transaction(requires_new: true) do
        segments = shift_segments(entry)
        next unless shift_exceptions(entry, segments).empty?

        segments.each { |segment| record_auto_approval!(segment, segments) }
      end
    rescue StandardError => e
      Rails.error.report(e, handled: true, severity: :error, context: { operation: "auto_approve_ordinary_shift", time_entry_id: entry.id })
      entry.reload
    end

    def record_auto_approval!(segment, segments)
      segment.update!(
        approval_status: "approved",
        approved_by: nil,
        approved_at: Time.current,
        approval_note: TimeEntry::AUTO_APPROVAL_NOTE
      )
      AuditLog.record!(
        action: "time_entry.auto_approved",
        auditable: segment,
        actor: nil,
        actor_kind: "system",
        source: "system",
        event_category: "approvals",
        metadata: {
          employee_id: segment.user_id,
          employee_name: segment.user&.full_name,
          work_date: segment.work_date&.iso8601,
          hours: segment.hours.to_f,
          rule: "ordinary_shift",
          max_shift_hours: Setting.auto_approve_max_shift_hours,
          shift_entry_ids: segments.map(&:id),
          shift_hours: Approvals::ReviewClassifier.shift_span_hours(segments).round(2)
        }
      )
    end

    # The clock entries of one shift, in order: segments a category switch
    # joined, with no more than SESSION_GAP_SECONDS between them.
    def shift_segments(entry)
      segments = [ entry ]
      while segments.size < MAX_SHIFT_SEGMENTS && (previous = adjacent_segment(segments.first, segments, :previous))
        segments.unshift(previous)
      end
      while segments.size < MAX_SHIFT_SEGMENTS && (following = adjacent_segment(segments.last, segments, :following))
        segments.push(following)
      end
      segments
    end

    def adjacent_segment(segment, seen, direction)
      scope = TimeEntry.clock_entries.where(user_id: segment.user_id).where.not(id: seen.map(&:id))
      gap = SESSION_GAP_SECONDS.seconds
      if direction == :previous
        return unless segment.clock_in_at

        scope.where(clock_out_at: (segment.clock_in_at - gap)..segment.clock_in_at).order(clock_out_at: :desc).first
      else
        return unless segment.clock_out_at

        scope.where(clock_in_at: segment.clock_out_at..(segment.clock_out_at + gap)).order(:clock_in_at).first
      end
    end

    def ensure_review_allowed!(entry, reviewer)
      raise AuthorizationError, OWN_TIME_REVIEW_MESSAGE unless reviewer.can_review_time_of?(entry.user_id)
    end

    def ensure_clock_override_allowed!(user, admin_override_by)
      return unless admin_override_by && admin_override_by.id == user.id
      return if admin_override_by.can_review_own_time?

      raise AuthorizationError, OWN_CLOCK_OVERRIDE_MESSAGE
    end

    def build_approval_note(existing_note, new_note)
      [ existing_note.presence, new_note.presence ]
        .compact
        .flat_map { |note| note.split(" | ").map(&:strip) }
        .reject(&:blank?)
        .uniq
        .join(" | ")
    end

    # Build session data from already-loaded entries (no extra queries).
    def session_data_from_loaded(todays_entries, active_entry)
      return nil unless active_entry

      chain = build_chain_from_loaded(todays_entries, active_entry)

      total_break_min = chain.sum { |e| e.total_break_minutes || 0 }

      completed = chain.reject { |e| e.id == active_entry.id }
      completed_work_seconds = completed.sum do |e|
        next 0 unless e.clock_out_at && e.clock_in_at
        raw = (e.clock_out_at - e.clock_in_at).to_i
        raw - ((e.total_break_minutes || 0) * 60)
      end

      segments = chain.map do |e|
        {
          category_name: e.time_category&.name || "Uncategorized",
          clock_in_at: e.clock_in_at,
          clock_out_at: e.clock_out_at,
          active: e.id == active_entry.id
        }
      end

      {
        original_clock_in_at: chain.first.clock_in_at,
        total_break_minutes: total_break_min,
        completed_work_seconds: completed_work_seconds,
        segments: segments
      }
    end

    # Walk backwards from the active entry through the pre-loaded entries.
    def build_chain_from_loaded(todays_entries, active_entry)
      sorted_desc = todays_entries.sort_by { |e| e.clock_in_at || Time.at(0) }.reverse

      chain = [ active_entry ]
      current = active_entry

      sorted_desc.each do |entry|
        next if entry.id == current.id
        next unless entry.clock_out_at && current.clock_in_at

        gap = (current.clock_in_at - entry.clock_out_at).abs
        if gap <= 5
          chain.unshift(entry)
          current = entry
        end
      end

      chain
    end

    # Schedule times are stored as wall-clock times in UTC (e.g., 7:30 PM stored
    # as 19:30 UTC). We need the current local wall-clock time in the same
    # representation so comparisons work correctly.
    def local_seconds_since_midnight
      local_now = Time.current.in_time_zone(business_timezone)
      local_now.seconds_since_midnight
    end

    def business_timezone
      BUSINESS_TIMEZONE
    end

    def location_policy
      Setting.clock_in_location_policy
    end

    def validate_clock_in_location!(user:, location:, admin_override_by:, clock_source:)
      return if admin_override_by.present? && admin_override_by.id != user.id
      return unless user.staff?
      return unless clock_source == "mobile"

      policy = location_policy
      return unless policy[:enabled]

      latitude = location_coordinate(location, :latitude)
      longitude = location_coordinate(location, :longitude)
      accuracy = location_coordinate(location, :accuracy_meters)&.to_f || 0.0

      if latitude.nil? || longitude.nil?
        raise ClockError, "Share your device location to clock in at #{policy[:name]}."
      end

      distance = haversine_distance_meters(
        latitude,
        longitude,
        policy.fetch(:latitude),
        policy.fetch(:longitude)
      )
      allowed_radius = policy.fetch(:radius_meters).to_f + accuracy.clamp(0, 250)
      return if distance <= allowed_radius

      raise ClockError, "Clock-in is only allowed while you are at #{policy[:name]}."
    end

    def location_coordinate(location, key)
      raw = location.respond_to?(:[]) ? (location[key] || location[key.to_s]) : nil
      return nil if raw.blank?

      Float(raw)
    rescue ArgumentError, TypeError
      nil
    end

    def haversine_distance_meters(lat1, lon1, lat2, lon2)
      earth_radius_meters = 6_371_000.0
      d_lat = degrees_to_radians(lat2 - lat1)
      d_lon = degrees_to_radians(lon2 - lon1)

      lat1_rad = degrees_to_radians(lat1)
      lat2_rad = degrees_to_radians(lat2)

      a = Math.sin(d_lat / 2)**2 +
        Math.cos(lat1_rad) * Math.cos(lat2_rad) * Math.sin(d_lon / 2)**2
      c = 2 * Math.atan2(Math.sqrt(a), Math.sqrt(1 - a))

      earth_radius_meters * c
    end

    def degrees_to_radians(value)
      value * Math::PI / 180
    end

    def validate_time_category_assignment!(user, category, admin_override_by:)
      assigned_categories = user.assigned_time_categories.active
      raise ClockError, "Choose a work category before clocking in" unless category
      return if assigned_categories.exists?(category.id)

      raise ClockError, "Selected work category is not assigned to this employee"
    end

    def ensure_active_entry_has_category!(entry)
      return if entry.time_category_id.present?

      assigned_categories = entry.user.assigned_time_categories.active.limit(2).to_a
      if assigned_categories.one?
        assigned_category = assigned_categories.first
        entry.time_category = assigned_category
        return assigned_category
      end

      raise ClockError, "Choose a work category before clocking out"
    end

    def validate_clock_in_time(now, schedule)
      buffer = (Setting.get("early_clock_in_buffer_minutes") || "5").to_i

      earliest_allowed = [ schedule.start_time.utc.seconds_since_midnight - (buffer * 60), 0 ].max
      latest_allowed = schedule.end_time.utc.seconds_since_midnight
      current_seconds = now.in_time_zone(business_timezone).seconds_since_midnight

      if current_seconds < earliest_allowed
        formatted_start = schedule.formatted_start_time
        errors_msg = "Your shift starts at #{formatted_start}. You can clock in starting at #{buffer} minutes before."
        raise ClockError, errors_msg
      end

      if latest_allowed > earliest_allowed && current_seconds > latest_allowed
        formatted_end = schedule.formatted_end_time
        raise ClockError, "Your shift ended at #{formatted_end}. Please submit a manual entry if you need to log time."
      end
    end

    def calculate_attendance_status(now, schedule)
      current_seconds = now.in_time_zone(business_timezone).seconds_since_midnight
      scheduled_start_seconds = schedule.start_time.utc.seconds_since_midnight
      buffer_seconds = (Setting.get("early_clock_in_buffer_minutes") || "5").to_i * 60

      if current_seconds < scheduled_start_seconds
        "early"
      elsif current_seconds <= scheduled_start_seconds + buffer_seconds
        "on_time"
      else
        "late"
      end
    end

    def can_clock_in_info(user, schedule, existing_entry: nil)
      active = existing_entry.nil? ? active_entry_for(user) : existing_entry
      return { allowed: false, reason: "already_clocked_in" } if active
      # Read-only (no lock): the authoritative check is in clock_in's transaction. This only
      # keeps the phone and kiosk from offering a clock-in that native timekeeping owns.
      if Payroll::PeriodOwnershipFence.work_date_fenced?(work_date: Time.current.in_time_zone(business_timezone).to_date, lock: nil)
        return { allowed: false, reason: Payroll::PeriodOwnershipFence::NATIVE_OWNED_CODE }
      end
      return { allowed: false, reason: "inactive_employee" } unless user.is_active?
      return { allowed: false, reason: "time_tracking_disabled" } unless user.time_tracking_enabled?
      return { allowed: false, reason: "categories_missing" } if user.assigned_time_categories.active.none?

      schedule_required = Setting.get("schedule_required_for_clock_in") == "true"
      if schedule_required && !schedule
        return { allowed: false, reason: "no_schedule" }
      end
      return { allowed: true, reason: nil } unless schedule

      buffer = (Setting.get("early_clock_in_buffer_minutes") || "5").to_i
      earliest_allowed = [ schedule.start_time.utc.seconds_since_midnight - (buffer * 60), 0 ].max
      latest_allowed = schedule.end_time.utc.seconds_since_midnight
      current_seconds = local_seconds_since_midnight

      if latest_allowed > earliest_allowed && current_seconds > latest_allowed
        { allowed: false, reason: "shift_ended" }
      elsif current_seconds >= earliest_allowed
        { allowed: true, reason: nil }
      else
        minutes_until = ((earliest_allowed - current_seconds) / 60).ceil
        { allowed: false, reason: "too_early", minutes_until: minutes_until }
      end
    end

    def broadcast_time_clock_update(event, user)
      ActionCable.server.broadcast("time_clock_updates", {
        type: "time_clock_update",
        event: event,
        user_id: user.id,
        timestamp: Time.current.iso8601
      })
    rescue StandardError => e
      Rails.logger.warn("TimeClockService broadcast failed: #{e.message}")
    end
  end
end
