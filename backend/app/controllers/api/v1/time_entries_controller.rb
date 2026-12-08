# frozen_string_literal: true

module Api
  module V1
    class TimeEntriesController < BaseController
      include PeriodOwnershipFenceRescuable

      PENDING_APPROVAL_SORTS = %w[work_date created_at employee hours approval_type category].freeze
      DELETE_LOCK_TIMEOUT = "5s"
      PAYROLL_BUSY_MESSAGE = "Payroll is working on this period right now. Try again in a minute.".freeze
      PENDING_APPROVAL_DIRECTIONS = %w[asc desc].freeze
      PENDING_APPROVAL_TYPES = %w[time_entry overtime both].freeze

      rescue_from ActiveRecord::Deadlocked, ActiveRecord::LockWaitTimeout do
        render json: { error: PAYROLL_BUSY_MESSAGE, code: "payroll_busy" }, status: :conflict
      end

      before_action :authenticate_user!
      before_action :require_staff!
      before_action :set_time_entry, only: [ :show, :update, :destroy, :reject_change, :approve, :deny, :approve_overtime, :deny_overtime ]
      before_action -> { require_capability!(:approve_time) }, only: [ :reject_change, :approve, :deny, :approve_overtime, :deny_overtime, :bulk_approve, :review_batch, :undo_review_batch, :undo_approval, :review_history ]

      around_action :check_expected_time_entry_version, only: [ :update, :approve, :deny, :approve_overtime, :deny_overtime ]

      # GET /api/v1/time_entries
      def index
        @time_entries = current_user.can_manage_team_time? ? TimeEntry.all : TimeEntry.for_user(current_user)
        @time_entries = @time_entries.eager_load(
          { user: [ :user_approval_groups, :assigned_time_categories ] },
          :time_category,
          :schedule,
          :approved_by,
          :overtime_approved_by,
          :time_entry_breaks
        )

        if params[:user_id].present? && current_user.can_manage_team_time?
          @time_entries = @time_entries.where(user_id: params[:user_id])
        end

        if params[:date].present?
          @time_entries = @time_entries.for_date(Date.parse(params[:date]))
        elsif params[:week].present?
          week_start = Date.parse(params[:week])
          week_end = week_start + 6.days
          @time_entries = @time_entries.where(work_date: week_start..week_end)
        elsif params[:start_date].present? && params[:end_date].present?
          @time_entries = @time_entries.where(work_date: Date.parse(params[:start_date])..Date.parse(params[:end_date]))
        end

        if params[:time_category_id].present?
          @time_entries = @time_entries.where(time_category_id: params[:time_category_id])
        end

        if params[:approval_status].present?
          @time_entries = @time_entries.where(approval_status: params[:approval_status])
        end

        if params[:exclude_approval_statuses].present?
          statuses = Array(params[:exclude_approval_statuses])
          @time_entries = @time_entries.where("approval_status IS NULL OR approval_status NOT IN (?)", statuses)
        end

        @time_entries = @time_entries.order(work_date: :desc, created_at: :desc)

        summary = calculate_summary(@time_entries)

        page = (params[:page] || 1).to_i
        per_page = (params[:per_page] || 50).to_i.clamp(1, 500)
        total_count = summary[:entry_count]
        @time_entries = @time_entries.offset((page - 1) * per_page).limit(per_page)

        @approval_hours = ::Payroll::ApprovalHours.for_entries(@time_entries.to_a)
        @employee_payroll_statuses = ::Payroll::EmployeeEntryStatus.new(entries: @time_entries.to_a, viewer: current_user).call

        render json: {
          time_entries: @time_entries.map { |entry| serialize_time_entry(entry) },
          pagination: {
            current_page: page,
            per_page: per_page,
            total_count: total_count,
            total_pages: (total_count.to_f / per_page).ceil,
            truncated: total_count > per_page
          },
          summary: summary
        }
      end

      # GET /api/v1/time_entries/:id
      def show
        @employee_payroll_statuses = ::Payroll::EmployeeEntryStatus.new(entries: [ @time_entry ], viewer: current_user).call
        render json: { time_entry: serialize_time_entry(@time_entry) }
      end

      # GET /api/v1/time_entries/:id/review_history
      def review_history
        entry = TimeEntry.find(params[:id])
        return render json: { error: "Time entry not found" }, status: :not_found unless current_user.can_review_time_of?(entry.user_id)

        render json: { entry_id: entry.id, changes: ::Approvals::ReviewHistory.new(entry).call }
      end

      # POST /api/v1/time_entries
      def create
        entry_owner = resolve_entry_owner
        return unless entry_owner
        selected_category = resolve_required_category(entry_owner, time_entry_params[:time_category_id])
        return if performed?

        @time_entry = entry_owner.time_entries.build(time_entry_params.except(:user_id, :time_category_id))
        @time_entry.time_category = selected_category
        @time_entry.entry_method = "manual"

        @time_entry.admin_override = true if current_user.can_manage_team_time? && entry_owner.id != current_user.id
        # Manual time always needs a separate, explicit approval action. This
        # keeps data entry distinct from authorization even when an admin logs
        # the shift on an employee's behalf.
        @time_entry.approval_status = "pending"

        saved = false
        overlap_error = nil
        TimeEntry.transaction do
          ::Payroll::AffectedOvertimeReview.lock([ entry_owner.id ]) do
            ::Payroll::PeriodOwnershipFence.require_work_date_writable!(work_date: @time_entry.work_date)
            overlap_error = TimeEntryOverlap.error_for(@time_entry, actor: current_user)
            raise ActiveRecord::Rollback if overlap_error

            saved = @time_entry.save
            raise ActiveRecord::Rollback unless saved

            AuditLog.record!(
              action: "time_entry.created",
              auditable: @time_entry,
              actor: current_user,
              event_category: "time_tracking",
              metadata: {
                employee_id: @time_entry.user_id,
                employee_name: @time_entry.user&.full_name,
                hours: @time_entry.hours.to_f,
                work_date: @time_entry.work_date.iso8601,
                entry_method: "manual",
                approval_status: @time_entry.approval_status
              }
            )
          end
        end

        if overlap_error
          render json: { error: overlap_error, code: "overlapping_shift" }, status: :unprocessable_entity
        elsif saved
          render json: { time_entry: serialize_time_entry(@time_entry) }, status: :created
        else
          render json: { error: @time_entry.errors.full_messages.join(", ") }, status: :unprocessable_entity
        end
      end

      # PATCH /api/v1/time_entries/:id
      def update
        unless @time_entry.editable_by?(current_user)
          return render json: { error: "You can only edit your own time entries" }, status: :forbidden
        end

        return perform_review_correction if params.dig(:time_entry, :review_action).present?

        return unless require_correction_reason_for_payroll_entry!

        was_denied = @time_entry.approval_status == "denied"
        supervisor_edit = current_user.can_manage_team_time? && !own_time_needs_another_approver?(@time_entry)
        if !supervisor_edit && @time_entry.approval_status == "denied"
          return render json: { error: "This shift was denied. Ask a manager to review it before making changes." }, status: :unprocessable_entity
        end
        original_change = EmployeeTimeChange.capture(@time_entry)
        old_values = {
          hours: @time_entry.hours.to_f,
          work_date: @time_entry.work_date.iso8601,
          description: @time_entry.description,
          time_category_id: @time_entry.time_category_id,
          overtime_status: @time_entry.overtime_status,
          start_time: @time_entry.formatted_start_time,
          clock_in_at: @time_entry.clock_in_at&.iso8601(6),
          clock_out_at: @time_entry.clock_out_at&.iso8601(6),
          end_time: @time_entry.formatted_end_time,
          break_minutes: @time_entry.break_minutes.to_i,
          breaks: audit_break_rows(@time_entry.time_entry_breaks.order(:start_time, :id))
        }

        update_params = time_entry_params.except(:user_id, :breaks).to_h.symbolize_keys
        update_params.delete(:time_category_id) if @time_entry.active? && update_params[:time_category_id].blank?
        if update_params.key?(:time_category_id) || (!@time_entry.active? && @time_entry.time_category_id.nil?)
          selected_category = resolve_required_category(@time_entry.user, update_params[:time_category_id])
          return if performed?
          update_params[:time_category_id] = selected_category.id
        end
        raw_clock_params = raw_time_entry_params.slice(:work_date, :start_time, :end_time)
        normalize_clock_entry_time_update(@time_entry, update_params, raw_clock_params)
        return if performed?

        break_update = build_break_update(@time_entry, update_params)
        return if performed?
        update_params[:break_minutes] = break_update[:total_minutes] if break_update

        @time_entry.assign_attributes(update_params)
        # A manager whose own time needs another approver edits it like an employee.
        pay_changed = payroll_relevant_changes?(@time_entry, break_update)
        if !supervisor_edit || pay_changed
          update_params[:approval_status] = "pending"
          update_params[:approved_by] = nil
          update_params[:approved_at] = nil
          update_params[:approval_note] = append_review_note(
            @time_entry.approval_note,
            actor_kind: supervisor_edit ? :admin : :employee
          )
        end

        if !supervisor_edit && @time_entry.clock_entry? && @time_entry.status == "completed"
          update_params[:original_employee_change] = original_change["approval_status"] == "pending" ? (@time_entry.original_employee_change.presence || original_change) : original_change
          update_params[:rejected_employee_change] = nil
          if @time_entry.will_save_change_to_end_time? || @time_entry.will_save_change_to_clock_out_at?
            update_params[:employee_corrected_clock_out] = true
          end
        elsif supervisor_edit && pay_changed
          update_params[:employee_corrected_clock_out] = false if @time_entry.will_save_change_to_end_time? || @time_entry.will_save_change_to_clock_out_at?
          update_params[:original_employee_change] = nil
          update_params[:rejected_employee_change] = nil
        end

        saved = false
        break_replace_error = nil
        overlap_error = nil
        @time_entry.transaction do
          ::Payroll::AffectedOvertimeReview.around(@time_entry, force: true) do
            original_work_date = @time_entry.work_date_in_database || @time_entry.work_date
            @time_entry.assign_attributes(update_params)
            ::Payroll::PeriodOwnershipFence.require_work_dates_writable!(
              work_dates: [ original_work_date, @time_entry.work_date ]
            )
            overlap_error = TimeEntryOverlap.error_for(@time_entry, actor: current_user)
            raise ActiveRecord::Rollback if overlap_error

            saved = @time_entry.update(update_params)
            if saved && break_update
              break_replace_error = if break_update[:retain_ids]
                update_retained_break_records(@time_entry, break_update[:breaks])
              else
                replace_break_records(@time_entry, break_update[:breaks])
              end
              raise ActiveRecord::Rollback if break_replace_error
            end
            raise ActiveRecord::Rollback unless saved

            if @time_entry.status == "completed" &&
               (old_values[:hours] != @time_entry.hours.to_f || old_values[:work_date] != @time_entry.work_date.iso8601 ||
                (was_denied && @time_entry.approval_status == "pending"))
              new_overtime = TimeClockService.check_overtime_status(@time_entry.user, @time_entry)
              overtime_attrs = { overtime_status: new_overtime }

              if !supervisor_edit || old_values[:overtime_status].in?([ "approved", "denied" ])
                overtime_attrs[:overtime_approved_by] = nil
                overtime_attrs[:overtime_approved_at] = nil
                overtime_attrs[:overtime_note] = nil
              end

              @time_entry.update!(overtime_attrs)
            end

            new_values = {
              hours: @time_entry.hours.to_f,
              work_date: @time_entry.work_date.iso8601,
              description: @time_entry.description,
              time_category_id: @time_entry.time_category_id,
              overtime_status: @time_entry.overtime_status,
              start_time: @time_entry.formatted_start_time,
              clock_in_at: @time_entry.clock_in_at&.iso8601(6),
              clock_out_at: @time_entry.clock_out_at&.iso8601(6),
              end_time: @time_entry.formatted_end_time,
              break_minutes: @time_entry.break_minutes.to_i,
              breaks: audit_break_rows(@time_entry.time_entry_breaks.reload.sort_by { |entry_break| [ entry_break.start_time, entry_break.id ] })
            }

            changes = old_values.each_with_object({}) do |(key, old_val), hash|
              new_val = new_values[key]
              hash[key] = { from: old_val, to: new_val } if old_val != new_val
            end

            AuditLog.record!(
              action: "time_entry.updated",
              auditable: @time_entry,
              actor: current_user,
              event_category: "time_tracking",
              changes: changes.presence,
              metadata: {
                hours: @time_entry.hours.to_f,
                work_date: @time_entry.work_date.iso8601,
                correction_reason: correction_reason,
                finalized_payroll_batch_ids: finalized_payroll_batches.map(&:public_id).presence
              }.compact
            )

            invalidate_payroll_exports!
          end
        end

        if overlap_error
          render json: { error: overlap_error, code: "overlapping_shift" }, status: :unprocessable_entity
        elsif break_replace_error
          render json: { error: break_replace_error }, status: :unprocessable_entity
        elsif saved
          render json: { time_entry: serialize_time_entry(@time_entry) }
        else
          render json: { error: @time_entry.errors.full_messages.join(", ") }, status: :unprocessable_entity
        end
      end

      # DELETE /api/v1/time_entries/:id
      def destroy
        return render_delete_refusal unless @time_entry.deletable_by?(current_user)

        return unless require_correction_reason_for_payroll_entry!

        entry_info = "#{@time_entry.hours}h on #{@time_entry.work_date}"
        entry_id = @time_entry.id

        refused = false
        TimeEntry.transaction do
          lock_entry_for_delete!
          unless @time_entry.deletable_by?(current_user)
            refused = true
            raise ActiveRecord::Rollback
          end

          ::Payroll::PeriodOwnershipFence.require_work_date_writable!(work_date: @time_entry.work_date)
          ::Payroll::SettlementCaseCoordinator.record_deletion!(@time_entry, actor: current_user)
          @time_entry.destroy!

          AuditLog.record!(
            action: "time_entry.deleted",
            actor: current_user,
            subject_type: "TimeEntry",
            subject_id: entry_id,
            subject_name: entry_info,
            event_category: "time_tracking",
            metadata: {
              correction_reason: correction_reason,
              finalized_payroll_batch_ids: finalized_payroll_batches.map(&:public_id).presence
            }.compact
          )

          invalidate_payroll_exports!
        end
        return render_delete_refusal if refused

        head :no_content
      rescue ActiveRecord::LockWaitTimeout, ActiveRecord::Deadlocked
        render json: { error: PAYROLL_BUSY_MESSAGE, code: "payroll_busy" }, status: :conflict
      end

      # ── Clock Actions ──

      # POST /api/v1/time_entries/clock_in
      def clock_in
        if current_user.can_manage_team_time? && params[:user_id].present?
          admin_override = current_user
          target_user = User.staff.find(params[:user_id])
        elsif current_user.can_manage_team_time? && params[:admin_override].present?
          admin_override = current_user
          target_user = current_user
        else
          admin_override = nil
          target_user = current_user
        end
        if admin_override && target_user.id == current_user.id && current_user.own_time_needs_another_approver?
          return render json: { error: TimeClockService::OWN_CLOCK_OVERRIDE_MESSAGE }, status: :forbidden
        end

        source = resolved_clock_source(target_user: target_user, admin_override: admin_override)
        entry = TimeClockService.clock_in(
          user: target_user,
          admin_override_by: admin_override,
          time_category_id: params[:time_category_id],
          clock_source: source,
          location: clock_location_params
        )
        render json: { time_entry: serialize_time_entry(eager_reload(entry)) }, status: :created
      rescue TimeClockService::AuthorizationError => e
        render json: { error: e.message }, status: :forbidden
      rescue TimeClockService::ClockError => e
        render json: { error: e.message }, status: :unprocessable_entity
      end

      # POST /api/v1/time_entries/clock_out
      def clock_out
        target_user = resolve_clock_target_user
        admin_override = (current_user.can_manage_team_time? && target_user.id != current_user.id) ? current_user : nil
        permitted = params.permit(:corrected_end_time, :description)
        entry = TimeClockService.clock_out(
          user: target_user,
          admin_override_by: admin_override,
          corrected_end_time: permitted[:corrected_end_time],
          description: permitted[:description]
        )
        render json: { time_entry: serialize_time_entry(eager_reload(entry)) }
      rescue TimeClockService::AuthorizationError => e
        render json: { error: e.message }, status: :forbidden
      rescue TimeClockService::ClockError => e
        render json: { error: e.message }, status: :unprocessable_entity
      end

      # POST /api/v1/time_entries/start_break
      def start_break
        target_user = resolve_clock_target_user
        admin_override = (current_user.can_manage_team_time? && target_user.id != current_user.id) ? current_user : nil
        entry = TimeClockService.start_break(user: target_user, admin_override_by: admin_override)
        render json: { time_entry: serialize_time_entry(eager_reload(entry)) }
      rescue TimeClockService::AuthorizationError => e
        render json: { error: e.message }, status: :forbidden
      rescue TimeClockService::ClockError => e
        render json: { error: e.message }, status: :unprocessable_entity
      end

      # POST /api/v1/time_entries/end_break
      def end_break
        target_user = resolve_clock_target_user
        admin_override = (current_user.can_manage_team_time? && target_user.id != current_user.id) ? current_user : nil
        entry = TimeClockService.end_break(user: target_user, admin_override_by: admin_override)
        render json: { time_entry: serialize_time_entry(eager_reload(entry)) }
      rescue TimeClockService::AuthorizationError => e
        render json: { error: e.message }, status: :forbidden
      rescue TimeClockService::ClockError => e
        render json: { error: e.message }, status: :unprocessable_entity
      end

      # POST /api/v1/time_entries/switch_category
      def switch_category
        target_user = resolve_clock_target_user
        admin_override = (current_user.can_manage_team_time? && target_user.id != current_user.id) ? current_user : nil
        source = resolved_clock_source(target_user: target_user, admin_override: admin_override)
        entry = TimeClockService.switch_category(
          user: target_user,
          time_category_id: params[:time_category_id],
          admin_override_by: admin_override,
          clock_source: source
        )
        render json: { time_entry: serialize_time_entry(eager_reload(entry)) }
      rescue TimeClockService::AuthorizationError => e
        render json: { error: e.message }, status: :forbidden
      rescue TimeClockService::ClockError => e
        render json: { error: e.message }, status: :unprocessable_entity
      end

      # GET /api/v1/time_entries/current_status
      def current_status
        render json: TimeClockService.current_status(user: current_user)
      end

      # ── Approval Actions ──

      # GET /api/v1/time_entries/pending_approvals
      def pending_approvals
        return render json: { error: "Manager or admin access required" }, status: :forbidden unless current_user.can_approve_time?

        filters = pending_approval_filter_params
        return if performed?

        filtered_entries = apply_pending_approval_filters(pending_approval_entries_scope, filters)
        sorted_entries = apply_pending_approval_sort(filtered_entries, filters[:sort], filters[:direction])

        page = [ (params[:page] || 1).to_i, 1 ].max
        per_page = (params[:per_page] || 250).to_i.clamp(1, 500)
        summary = pending_approvals_summary(filtered_entries)
        total_count = summary[:entry_count]
        entries = sorted_entries.offset((page - 1) * per_page).limit(per_page).to_a
        @missed_payroll_cutoff_ids = ::Payroll::EntryCutoffWarnings.call(entries)
        pending_overtime = entries.select { |entry| entry.overtime_status == "pending" }
        allocations = ::Payroll::AffectedOvertimeReview.projected_allocations_for(pending_overtime)
        @pending_overtime_hours = pending_overtime.to_h { |entry| [ entry.id, allocations[entry.id].to_h.fetch(:overtime_hours, 0).to_f ] }
        @review_kinds = ::Approvals::ReviewClassifier.call(entries, viewer: current_user)

        render json: {
          pending_entries: entries.map { |e| serialize_time_entry(e) },
          count: total_count,
          review_summary: review_summary(entries, complete: total_count <= page * per_page && page == 1),
          pagination: {
            current_page: page,
            per_page: per_page,
            total_count: total_count,
            total_pages: (total_count.to_f / per_page).ceil,
            truncated: total_count > page * per_page
          },
          summary: summary,
          filters: serialize_pending_approval_filters(filters),
          sort: {
            field: filters[:sort],
            direction: filters[:direction]
          }
        }
      end

      # POST /api/v1/time_entries/:id/approve
      def approve
        # Only overtime the approver could see; approval can newly flag more.
        include_overtime = ActiveModel::Type::Boolean.new.cast(params[:include_overtime]) && @time_entry.overtime_status == "pending"
        action = include_overtime ? "Time entry approved; waiting overtime included when ready" : "Time entry approved"
        entry = with_export_invalidation(@time_entry, approval_change_reason(action)) do
          approved = TimeClockService.approve_entry(entry: @time_entry, approved_by: current_user, note: params[:note])
          if include_overtime && overtime_ready_for_approval?(approved)
            TimeClockService.approve_overtime(entry: approved, approved_by: current_user, note: params[:note])
          else
            approved
          end
        end
        @missed_payroll_cutoff_ids = ::Payroll::EntryCutoffWarnings.call([ entry ])
        render json: { time_entry: serialize_time_entry(entry) }
      rescue TimeClockService::AuthorizationError => e
        render json: { error: e.message }, status: :forbidden
      rescue TimeClockService::ClockError => e
        render json: { error: e.message }, status: :unprocessable_entity
      end

      def reject_change
        entry = EmployeeTimeChange.reject!(entry: @time_entry, actor: current_user,
                                           version: params[:expected_version], note: params[:note])
        render json: { time_entry: serialize_time_entry(entry) }
      rescue EmployeeTimeChange::Stale
        render_stale_time_entry
      rescue TimeClockService::AuthorizationError => e
        render json: { error: e.message }, status: :forbidden
      rescue TimeClockService::ClockError, ActiveRecord::RecordInvalid => e
        render json: { error: e.message }, status: :unprocessable_entity
      end

      # POST /api/v1/time_entries/:id/deny
      def deny
        entry = with_export_invalidation(@time_entry, approval_change_reason("Time entry denied")) do
          TimeClockService.deny_entry(entry: @time_entry, denied_by: current_user, note: params[:note])
        end
        render json: { time_entry: serialize_time_entry(entry) }
      rescue TimeClockService::AuthorizationError => e
        render json: { error: e.message }, status: :forbidden
      rescue TimeClockService::ClockError => e
        render json: { error: e.message }, status: :unprocessable_entity
      end

      # POST /api/v1/time_entries/:id/approve_overtime
      def approve_overtime
        entry = with_export_invalidation(@time_entry, approval_change_reason("Overtime approved")) do
          TimeClockService.approve_overtime(entry: @time_entry, approved_by: current_user, note: params[:note])
        end
        @missed_payroll_cutoff_ids = ::Payroll::EntryCutoffWarnings.call([ entry ])
        render json: { time_entry: serialize_time_entry(entry) }
      rescue TimeClockService::AuthorizationError => e
        render json: { error: e.message }, status: :forbidden
      rescue TimeClockService::ClockError => e
        render json: { error: e.message }, status: :unprocessable_entity
      end

      # POST /api/v1/time_entries/:id/deny_overtime
      def deny_overtime
        entry = with_export_invalidation(@time_entry, approval_change_reason("Overtime denied")) do
          TimeClockService.deny_overtime(entry: @time_entry, denied_by: current_user, note: params[:note])
        end
        render json: { time_entry: serialize_time_entry(entry) }
      rescue TimeClockService::AuthorizationError => e
        render json: { error: e.message }, status: :forbidden
      rescue TimeClockService::ClockError => e
        render json: { error: e.message }, status: :unprocessable_entity
      end

      # POST /api/v1/time_entries/review_batch
      # Body: { items: [{ id, version, approve_time, approve_overtime, overtime_hours }], mode, note }
      # Header: Idempotency-Key. All or nothing; see Approvals::ApproveReviewBatch.
      def review_batch
        result = ::Approvals::ApproveReviewBatch.call(
          actor: current_user,
          items: review_batch_items_param,
          idempotency_key: request.headers["Idempotency-Key"],
          mode: params[:mode],
          note: params[:note]
        )
        render json: serialize_review_batch(result.batch).merge(replayed: result.replayed), status: result.replayed ? :ok : :created
      rescue ::Approvals::ApproveReviewBatch::Error => e
        render_review_error(e)
      end

      # POST /api/v1/time_entries/review_batches/:review_batch_id/undo
      # Body (optional): { entry_ids: [...] } to undo part of the batch.
      def undo_review_batch
        batch = ::ReviewBatch.find_by(public_id: params[:review_batch_id].to_s)
        return render json: { error: "Approval not found", code: "not_found" }, status: :not_found unless batch

        entry_ids = params.key?(:entry_ids) ? Array(params[:entry_ids]).map(&:to_i) : nil
        undo_and_render(batch, entry_ids)
      end

      # POST /api/v1/time_entries/:id/undo_approval
      # Undoes this shift's most recent review-batch approval.
      def undo_approval
        item = ReviewBatchItem.active.where(time_entry_id: params[:id].to_i).order(created_at: :desc, id: :desc).first
        return render json: { error: "There's no recent approval to undo for this shift", code: "not_found" }, status: :not_found unless item

        undo_and_render(item.review_batch, [ item.time_entry_id ])
      end

      # POST /api/v1/time_entries/bulk_approve
      def bulk_approve
        entry_ids = Array(params[:entry_ids]).filter_map do |value|
          integer_id = value.to_i
          integer_id if integer_id.positive?
        end.uniq
        if entry_ids.empty?
          return render json: { error: "Select at least one pending entry to approve" }, status: :unprocessable_entity
        end
        if entry_ids.length > 100
          return render json: { error: "Approve at most 100 entries at a time" }, status: :unprocessable_entity
        end

        note = params[:note].presence

        updated_entries = []
        error_message = nil
        ActiveRecord::Base.transaction do
          # Bulk review uses the same employee-before-entry lock order as
          # individual approval and clock writes, across every selected owner.
          User.lock_employees!(TimeEntry.where(id: entry_ids).select(:user_id))
          entries_by_id = TimeEntry.where(id: entry_ids).order(:id).lock.index_by(&:id)
          missing_ids = entry_ids - entries_by_id.keys
          if missing_ids.any?
            error_message = "One or more selected entries could not be found"
            raise ActiveRecord::Rollback
          end
          if entries_by_id.each_value.any? { |entry| own_time_needs_another_approver?(entry) }
            raise TimeClockService::AuthorizationError, "#{TimeClockService::OWN_TIME_REVIEW_MESSAGE}. Deselect your own entries and try again."
          end

          ::Payroll::AffectedOvertimeReview.around_entries(entries_by_id.values, force: true) do
            entry_ids.each do |entry_id|
              entry = entries_by_id.fetch(entry_id)
              unless entry.approval_status == "pending" || entry.overtime_status == "pending"
                error_message = "One or more selected entries are no longer pending approval"
                raise ActiveRecord::Rollback
              end

              approval_changes = []
              if entry.approval_status == "pending"
                entry = TimeClockService.approve_entry(entry: entry, approved_by: current_user, note: note)
                approval_changes << "Time entry approved"
              end
              if entry.overtime_status == "pending"
                entry = TimeClockService.approve_overtime(entry: entry, approved_by: current_user, note: note)
                approval_changes << "Overtime approved"
              end
              invalidate_exports_for_entry!(entry, approval_change_reason(approval_changes.join(" and "), note))

              updated_entries << eager_reload(entry)
            end
          end
        end

        if error_message
          return render json: { error: error_message }, status: :unprocessable_entity
        end

        @missed_payroll_cutoff_ids = ::Payroll::EntryCutoffWarnings.call(updated_entries)
        render json: {
          time_entries: updated_entries.map { |entry| serialize_time_entry(entry) },
          count: updated_entries.length
        }
      rescue TimeClockService::AuthorizationError => e
        render json: { error: e.message }, status: :forbidden
      rescue TimeClockService::ClockError => e
        render json: { error: e.message }, status: :unprocessable_entity
      end

      # GET /api/v1/time_entries/whos_working
      def whos_working
        return render json: { error: "Manager or admin access required" }, status: :forbidden unless current_user.can_manage_team_time?

        render json: { workers: WhosWorkingQuery.call }
      end

      private

      def review_batch_items_param
        Array(params[:items]).map do |item|
          item.respond_to?(:permit) ? item.permit(:id, :version, :approve_time, :approve_overtime, :overtime_hours).to_h : {}
        end
      end

      def undo_and_render(batch, entry_ids)
        entries = ::Approvals::UndoReviewBatch.call(batch: batch, actor: current_user, entry_ids: entry_ids)
        render json: {
          review_batch_id: batch.public_id,
          undone_count: entries.size,
          time_entries: entries.map { |entry| review_entry_state(entry) }
        }
      rescue ::Approvals::ApproveReviewBatch::Error => e
        render_review_error(e)
      end

      def render_review_error(error)
        render json: { error: error.message, code: error.code }.merge(error.details), status: error.status
      end

      def serialize_review_batch(batch)
        items = batch.review_batch_items.order(:time_entry_id).to_a
        entries = TimeEntry.where(id: items.map(&:time_entry_id)).index_by(&:id)
        {
          review_batch_id: batch.public_id,
          approved_count: items.count(&:approved_time),
          overtime_approved_count: items.count(&:approved_overtime),
          hours: batch.hours.to_f,
          undo_expires_at: batch.undo_expires_at.iso8601,
          undone: batch.undone_at.present?,
          time_entries: items.filter_map { |item| entries[item.time_entry_id] && review_entry_state(entries[item.time_entry_id]) }
        }
      end

      def review_entry_state(entry)
        { id: entry.id, version: entry.lock_version, approval_status: entry.approval_status, overtime_status: entry.overtime_status }
      end

      # Counts per kind and per person for the loaded entries. complete is false
      # when the list is paged, so a client never treats a page as the whole queue.
      def review_summary(entries, complete:)
        by_kind = entries.group_by { |entry| @review_kinds.dig(entry.id, :review_kind) }
        {
          complete: complete,
          ordinary_count: by_kind.fetch(::Approvals::ReviewClassifier::ORDINARY, []).size,
          ordinary_hours: by_kind.fetch(::Approvals::ReviewClassifier::ORDINARY, []).sum { |entry| entry.hours.to_f }.round(2),
          needs_look_count: by_kind.fetch(::Approvals::ReviewClassifier::NEEDS_LOOK, []).size,
          batch_limit: ::Approvals::ApproveReviewBatch::MAX_ITEMS,
          ordinary_max_shift_hours: Setting.auto_approve_max_shift_hours,
          by_person: entries.group_by(&:user_id).map do |_user_id, rows|
            user = rows.first.user
            ordinary = rows.select { |entry| @review_kinds.dig(entry.id, :review_kind) == ::Approvals::ReviewClassifier::ORDINARY }
            {
              user_id: user.id,
              full_name: user.full_name,
              ordinary_count: ordinary.size,
              ordinary_hours: ordinary.sum { |entry| entry.hours.to_f }.round(2),
              needs_look_count: rows.size - ordinary.size
            }
          end.sort_by { |row| row[:full_name].to_s.downcase }
        }
      end

      # The signed-in manager's own entry while "Managers can approve their own time" is off.
      def own_time_needs_another_approver?(entry)
        @own_time_needs_another_approver = current_user.own_time_needs_another_approver? if @own_time_needs_another_approver.nil?
        @own_time_needs_another_approver && entry.user_id == current_user.id
      end

      # TimeEntry#lock! acquires the employee lock before reloading the entry.
      # Keep the comparison and the entire write in that same transaction so a
      # change after a client's preflight GET cannot slip past the check.
      def check_expected_time_entry_version
        attributes = action_name == "update" ? params[:time_entry] : params
        return yield unless attributes&.key?(:expected_version)
        return yield if action_name == "update" && attributes[:review_action].present?

        @time_entry.with_lock do
          version = attributes[:expected_version]
          if version.to_s.match?(/\A\d+\z/) && @time_entry.lock_version == version.to_i
            yield
            raise ActiveRecord::Rollback unless response.successful?
          else
            render_stale_time_entry
          end
        end
      end

      def render_stale_time_entry
        @skip_time_entry_request_audit = true
        render json: { error: "This shift changed since you opened it. Nothing was saved.", code: "stale_entry" }, status: :conflict
      end

      # Stale version refusals must not create a fallback request audit.
      def write_default_audit_event
        super unless @skip_time_entry_request_audit
      end

      def with_export_invalidation(entry, reason)
        TimeEntry.transaction do
          updated_entry = yield
          invalidate_exports_for_entry!(entry, reason)
          updated_entry
        end
      end

      def invalidate_exports_for_entry!(entry, reason)
        ReportExport.invalidate_for_entry!(
          entry_id: entry.id,
          changed_by: current_user,
          reason: reason
        )
      end

      # A week with an unresolved break or overnight placement holds its overtime;
      # the time can still be approved and the overtime stays visibly waiting.
      def overtime_ready_for_approval?(entry)
        allocation = ::Payroll::AffectedOvertimeReview.allocation_for(entry)
        allocation.present? && allocation[:hold_reason].blank?
      end

      # Taken before the delete's eligibility check, so nothing that would make
      # the entry ineligible can commit in between:
      # - Payroll finalization holds time_entries IN SHARE MODE until its batch
      #   commits; ROW EXCLUSIVE conflicts with it, so either this delete
      #   commits first (the finalizer then never sees the row) or it waits and
      #   the check reads the finalized batch.
      # - Approvals take the employee lock and this row; lock! takes both.
      # - A protecting export takes FOR SHARE on its entries (ReportExport),
      #   which conflicts with the FOR UPDATE row lock lock! takes.
      def lock_entry_for_delete!
        connection = TimeEntry.connection
        connection.execute("SET LOCAL lock_timeout = #{connection.quote(DELETE_LOCK_TIMEOUT)}")
        connection.execute("LOCK TABLE time_entries IN ROW EXCLUSIVE MODE")
        @time_entry.lock!
      end

      def render_delete_refusal
        render json: { error: TimeEntry::EMPLOYEE_DELETE_REFUSAL, code: "delete_not_allowed" }, status: :forbidden
      end

      def approval_change_reason(action, note = params[:note])
        note.present? ? "#{action}; note: #{note.to_s.strip}" : action
      end

      def perform_review_correction
        return render json: { error: "Only managers and admins can submit this correction" }, status: :forbidden unless current_user.can_manage_team_time?
        if own_time_needs_another_approver?(@time_entry)
          return render json: { error: TimeEntryReviewCorrection::OWN_TIME_MESSAGE }, status: :forbidden
        end

        attributes = params.require(:time_entry).permit(:review_action, :expected_version, :stop_date, :end_time, :time_category_id, :description).to_h
        TimeEntryReviewCorrection.call(entry: @time_entry, actor: current_user,
                                       action: attributes.delete("review_action"), attributes: attributes,
                                       reason: correction_reason)
        render json: { time_entry: serialize_time_entry(@time_entry) }
      rescue TimeEntryReviewCorrection::StaleEntryError
        render_stale_time_entry
      rescue TimeEntryReviewCorrection::CorrectionError => e
        render json: { error: e.message }, status: :unprocessable_entity
      end

      def require_correction_reason_for_payroll_entry!
        return true if active_payroll_exports.empty? && finalized_payroll_batches.empty?
        return true if correction_reason.present?

        render json: {
          error: finalized_payroll_batches.any? ?
            "This shift is included in a locked payroll batch. Add a short reason so the payroll history stays clear." :
            "You downloaded a complete report that includes this shift. Add a short reason so the report history stays clear.",
          code: "correction_reason_required",
          export_references: active_payroll_exports.map(&:public_id),
          payroll_batch_ids: finalized_payroll_batches.map(&:public_id)
        }, status: :unprocessable_entity
        false
      end

      def active_payroll_exports
        @active_payroll_exports ||= ReportExport.active_for_entry(@time_entry.id).order(generated_at: :desc).to_a
      end

      def finalized_payroll_batches
        @finalized_payroll_batches ||= @time_entry.finalized_payroll_batches.order(finalized_at: :desc).to_a
      end

      def correction_reason
        @correction_reason ||= params[:correction_reason].to_s.strip.presence
      end

      def invalidate_payroll_exports!
        return if active_payroll_exports.empty?

        ReportExport.invalidate_for_entry!(
          entry_id: @time_entry.id,
          correction_reason: correction_reason,
          changed_by: current_user
        )
      end

      def eager_reload(entry)
        TimeEntry.eager_load(
          { user: [ :user_approval_groups, :assigned_time_categories ] },
          :time_category,
          :schedule,
          :approved_by,
          :overtime_approved_by,
          :time_entry_breaks
        ).find(entry.id)
      end

      def resolve_clock_target_user
        if current_user.can_manage_team_time? && params[:user_id].present?
          User.staff.find(params[:user_id])
        else
          current_user
        end
      end

      def resolved_clock_source(target_user:, admin_override:)
        return "admin" if admin_override.present? && target_user.id != current_user.id

        "mobile"
      end

      def set_time_entry
        scope = current_user.can_manage_team_time? ? TimeEntry : current_user.time_entries
        @time_entry = scope.find(params[:id])
      rescue ActiveRecord::RecordNotFound
        render json: { error: "Time entry not found" }, status: :not_found
      end

      def time_entry_params
        permitted = params.require(:time_entry).permit(
          :work_date,
          :start_time,
          :end_time,
          :hours,
          :description,
          :time_category_id,
          :break_minutes,
          :user_id,
          breaks: [ :id, :start_time, :end_time, :_destroy ]
        )
        normalize_manual_time(permitted, :start_time)
        normalize_manual_time(permitted, :end_time)
        permitted
      end

      def normalize_manual_time(params_hash, field)
        val = params_hash[field]
        return unless val.present? && val.is_a?(String) && val.match?(/\A\d{1,2}:\d{2}\z/)

        h, m = val.split(":").map(&:to_i)
        return unless h.between?(0, 23) && m.between?(0, 59)

        tz = ActiveSupport::TimeZone[TimeClockService::BUSINESS_TIMEZONE]
        params_hash[field] = tz.local(2000, 1, 1, h, m, 0)
      end

      def normalize_clock_entry_time_update(entry, params_hash, raw_params = {})
        return unless entry.clock_entry?

        target_work_date = raw_params[:work_date].presence || params_hash[:work_date].presence || entry.work_date
        # Date corrections relocate the whole shift; the audit and revision ledger
        # retain the original actual punches. Explicit endpoint edits take precedence.
        day_delta = (Date.parse(target_work_date.to_s) - entry.work_date).to_i
        start_value = raw_params[:start_time].presence || params_hash[:start_time]
        start_to_resolve = start_value.presence || (entry.start_time if day_delta.nonzero?)
        corrected_start = clock_time_on_work_date(start_to_resolve, target_work_date) if start_to_resolve.present?

        if corrected_start
          if entry.active? && corrected_start > Time.current
            return render json: { error: "Clock-in time cannot be in the future for an active entry" }, status: :unprocessable_entity
          end

          first_break = entry.time_entry_breaks.order(:start_time).first
          if first_break && corrected_start >= first_break.start_time.advance(days: day_delta)
            return render json: { error: "Clock-in time must be before the first break" }, status: :unprocessable_entity
          end

          params_hash[:start_time] = corrected_start
          params_hash[:clock_in_at] = start_value.present? ? corrected_start : entry.clock_in_at&.advance(days: day_delta)
        end

        if entry.active?
          params_hash.delete(:end_time)
          params_hash.delete(:hours)
        else
          end_value = raw_params[:end_time].presence || params_hash[:end_time]
          end_to_resolve = end_value.presence || (entry.end_time if day_delta.nonzero?)
          return unless end_to_resolve.present?

          start_reference = corrected_start || clock_time_on_work_date(entry.start_time, target_work_date)
          corrected_end = clock_time_on_work_date(end_to_resolve, target_work_date, after: start_reference)

          actual_end = end_value.present? ? corrected_end : entry.clock_out_at&.advance(days: day_delta)
          if corrected_end > Time.current || (actual_end && actual_end > Time.current)
            return render json: { error: "Clock-out time cannot be in the future" }, status: :unprocessable_entity
          end

          params_hash[:end_time] = corrected_end
          params_hash[:clock_out_at] = actual_end
        end
      rescue ArgumentError
        render json: { error: "Clock times are invalid" }, status: :unprocessable_entity
      end

      def clock_time_on_work_date(value, work_date, after: nil)
        return Time.iso8601(value) if iso_timestamp_with_zone?(value)

        time_on_work_date(value, Date.parse(work_date.to_s), after: after)
      end

      def iso_timestamp_with_zone?(value)
        value.is_a?(String) && value.match?(/\A\d{4}-\d{2}-\d{2}T.*(?:Z|[+-]\d{2}:?\d{2})\z/)
      end

      def raw_time_entry_params
        params.require(:time_entry).permit(:work_date, :start_time, :end_time).to_h.symbolize_keys
      end

      def build_break_update(entry, update_params)
        raw_breaks = params.require(:time_entry)[:breaks]
        if raw_breaks.nil?
          if entry.time_entry_breaks.exists?
            submitted_minutes = update_params[:break_minutes].nil? ? nil : update_params[:break_minutes].to_i
            if update_params.key?(:break_minutes) && submitted_minutes != entry.break_minutes
              render json: { error: "Edit or remove the detailed breaks to change their total duration" }, status: :unprocessable_entity
              return nil
            end
            day_delta = (Date.parse((update_params[:work_date].presence || entry.work_date).to_s) - entry.work_date).to_i
            if day_delta.nonzero?
              shifted = entry.time_entry_breaks.map do |row|
                { id: row.id, start_time: row.start_time.advance(days: day_delta),
                  end_time: row.end_time&.advance(days: day_delta), duration_minutes: row.duration_minutes }
              end
              validate_retained_breaks(entry, update_params, rows: shifted)
              return nil if performed?

              return { breaks: shifted, total_minutes: entry.break_minutes, retain_ids: true }
            end
            validate_retained_breaks(entry, update_params)
          end
          return nil
        end

        raw_break_rows = Array(raw_breaks).filter { |raw_break| raw_break.respond_to?(:to_h) || raw_break.respond_to?(:to_unsafe_h) }
        return nil if raw_break_rows.empty? && !entry.time_entry_breaks.exists?

        if entry.active?
          render json: { error: "Break details can only be corrected after clock-out" }, status: :unprocessable_entity
          return nil
        end

        work_date = Date.parse((update_params[:work_date].presence || entry.work_date).to_s)
        start_boundary = time_on_work_date(update_params[:start_time].presence || entry.start_time, work_date)
        end_boundary = time_on_work_date(update_params[:end_time].presence || entry.end_time, work_date, after: start_boundary)

        normalized = raw_break_rows.filter_map do |raw_break|
          raw_break = raw_break.respond_to?(:to_unsafe_h) ? raw_break.to_unsafe_h : raw_break.to_h
          next if ActiveModel::Type::Boolean.new.cast(raw_break[:_destroy] || raw_break["_destroy"])

          start_value = raw_break[:start_time] || raw_break["start_time"]
          end_value = raw_break[:end_time] || raw_break["end_time"]
          next if start_value.blank? && end_value.blank?

          if start_value.blank? || end_value.blank?
            render json: { error: "Each break needs both a start and end time" }, status: :unprocessable_entity
            return nil
          end

          break_start = time_on_work_date(start_value, work_date, after: start_boundary - 1.second)
          break_end = time_on_work_date(end_value, work_date, after: break_start)

          if break_start < start_boundary || break_end > end_boundary
            render json: { error: "Breaks must fall within the entry start and end time" }, status: :unprocessable_entity
            return nil
          end

          { start_time: break_start, end_time: break_end, duration_minutes: ((break_end - break_start) / 60).round }
        end

        sorted = normalized.sort_by { |row| row[:start_time] }
        sorted.each_cons(2) do |left, right|
          if left[:end_time] > right[:start_time]
            render json: { error: "Breaks cannot overlap" }, status: :unprocessable_entity
            return nil
          end
        end

        { breaks: sorted, total_minutes: sorted.sum { |row| row[:duration_minutes].to_i } }
      rescue Date::Error, ArgumentError
        render json: { error: "Break times are invalid" }, status: :unprocessable_entity
        nil
      end

      def validate_retained_breaks(entry, update_params, rows: entry.time_entry_breaks)
        return if (update_params.keys & %i[work_date start_time end_time]).empty?

        work_date = Date.parse((update_params[:work_date].presence || entry.work_date).to_s)
        starts_at = time_on_work_date(update_params[:start_time].presence || entry.start_time, work_date)
        ends_at = entry.active? ? Time.current : time_on_work_date(update_params[:end_time].presence || entry.end_time, work_date, after: starts_at)
        invalid_break = rows.any? do |row|
          (!entry.active? && row[:end_time].nil?) || row[:start_time] < starts_at || row[:start_time] > ends_at ||
            (row[:end_time] && row[:end_time] > ends_at)
        end
        if invalid_break
          render json: { error: "Breaks must fall within the entry start and end time" }, status: :unprocessable_entity
        end
      rescue Date::Error, ArgumentError
        render json: { error: "Break times are invalid" }, status: :unprocessable_entity
      end

      def time_on_work_date(value, work_date, after: nil)
        return Time.iso8601(value) if iso_timestamp_with_zone?(value)

        seconds = 0
        if !value.is_a?(String) && value.respond_to?(:in_time_zone)
          local = value.in_time_zone(TimeClockService::BUSINESS_TIMEZONE)
          hour = local.hour
          minute = local.min
          seconds = local.sec + local.subsec
        else
          match = value.to_s.match(/\A(\d{1,2}):(\d{2})\z/)
          raise ArgumentError, "Invalid time" unless match

          hour = match[1].to_i
          minute = match[2].to_i
          raise ArgumentError, "Invalid time" unless hour.between?(0, 23) && minute.between?(0, 59)
        end

        tz = ActiveSupport::TimeZone[TimeClockService::BUSINESS_TIMEZONE]
        resolved = tz.local(work_date.year, work_date.month, work_date.day, hour, minute, seconds)
        resolved += 1.day if after.present? && resolved <= after
        resolved
      end

      def update_retained_break_records(entry, break_rows)
        break_rows.each do |row|
          entry_break = entry.time_entry_breaks.find(row.fetch(:id))
          unless entry_break.update(row.slice(:start_time, :end_time))
            return entry_break.errors.full_messages.to_sentence
          end
        end
        nil
      end

      def replace_break_records(entry, break_rows)
        entry.time_entry_breaks.destroy_all
        break_rows.each do |row|
          entry_break = entry.time_entry_breaks.create(row)
          return entry_break.errors.full_messages.to_sentence unless entry_break.persisted?
        end
        nil
      end

      def audit_break_rows(breaks)
        breaks.map do |entry_break|
          {
            start_time: entry_break.start_time&.iso8601(6),
            end_time: entry_break.end_time&.iso8601(6),
            duration_minutes: entry_break.duration_minutes.to_i
          }
        end
      end

      PAYROLL_REVIEW_ATTRIBUTES = %w[
        work_date start_time end_time hours break_minutes time_category_id clock_in_at clock_out_at
      ].freeze

      def payroll_relevant_changes?(entry, break_update)
        changed_attributes = entry.changes.keys
        return true if (changed_attributes & PAYROLL_REVIEW_ATTRIBUTES).any?
        return false unless break_update

        existing_breaks = entry.time_entry_breaks.order(:start_time, :id).map do |entry_break|
          [ entry_break.start_time, entry_break.end_time, entry_break.duration_minutes.to_i ]
        end
        submitted_breaks = break_update.fetch(:breaks).map do |row|
          [ row.fetch(:start_time), row.fetch(:end_time), row.fetch(:duration_minutes).to_i ]
        end
        existing_breaks != submitted_breaks
      end

      def resolve_entry_owner
        requested_user_id = time_entry_params[:user_id]
        return current_user if requested_user_id.blank?

        unless current_user.can_manage_team_time?
          render json: { error: "Only managers and admins can create entries for other users" }, status: :forbidden
          return nil
        end

        user = User.staff.find_by(id: requested_user_id)
        unless user
          render json: { error: "Selected user is invalid" }, status: :unprocessable_entity
          return nil
        end

        user
      end

      def resolve_required_category(user, requested_category_id)
        assigned = user.assigned_time_categories.active
        if requested_category_id.present?
          category = assigned.find_by(id: requested_category_id)
          unless category
            render json: { error: "Selected work category is inactive or not assigned to this person" }, status: :unprocessable_entity
          end
          return category
        end

        categories = assigned.limit(2).to_a
        return categories.first if categories.one?

        message = categories.empty? ?
          "Assign an active work category to this person before logging time" :
          "Choose a work category for this time entry"
        render json: { error: message }, status: :unprocessable_entity
        nil
      end

      def serialize_time_entry(entry)
        tz = TimeClockService::BUSINESS_TIMEZONE
        {
          payroll_hours_by_date: @approval_hours&.segments_for(entry),
          id: entry.id,
          version: entry.lock_version,
          original_employee_change: EmployeeTimeChange.presentation(entry),
          rejected_employee_change: entry.rejected_employee_change,
          work_date: entry.work_date.iso8601,
          start_time: entry.start_time&.in_time_zone(tz)&.strftime("%H:%M"),
          end_time: entry.end_time&.in_time_zone(tz)&.strftime("%H:%M"),
          formatted_start_time: entry.formatted_start_time,
          formatted_end_time: entry.formatted_end_time,
          hours: entry.hours.to_f,
          needs_administrator_correction: entry.needs_administrator_correction?,
          break_minutes: entry.break_minutes,
          description: entry.description,
          entry_method: entry.entry_method,
          clock_source: entry.clock_source,
          status: entry.status,
          admin_override: entry.admin_override,
          attendance_status: entry.attendance_status,
          payroll_status: @employee_payroll_statuses&.fetch(entry.id, nil),
          approval_status: entry.approval_status,
          auto_approved: entry.auto_approved?,
          overtime_status: entry.overtime_status,
          approval_reasons: approval_reasons_for(entry),
          needs_another_approver: own_time_needs_another_approver?(entry),
          clock_in_at: entry.clock_in_at&.iso8601(6),
          clock_out_at: entry.clock_out_at&.iso8601(6),
          approved_by: entry.approved_by ? {
            id: entry.approved_by.id,
            full_name: entry.approved_by.full_name
          } : nil,
          approved_at: entry.approved_at&.iso8601,
          approval_note: entry.approval_note,
          employee_corrected_clock_out: entry.employee_corrected_clock_out,
          overtime_approved_by: entry.overtime_approved_by ? {
            id: entry.overtime_approved_by.id,
            full_name: entry.overtime_approved_by.full_name
          } : nil,
          overtime_approved_at: entry.overtime_approved_at&.iso8601,
          overtime_note: entry.overtime_note,
          schedule: entry.schedule ? {
            id: entry.schedule.id,
            start_time: entry.schedule.formatted_start_time,
            end_time: entry.schedule.formatted_end_time
          } : nil,
          breaks: entry.time_entry_breaks.sort_by(&:start_time).map { |b|
            {
              id: b.id,
              start_time: b.start_time.iso8601(6),
              end_time: b.end_time&.iso8601(6),
              duration_minutes: b.duration_minutes,
              active: b.active?
            }
          },
          user: {
            id: entry.user.id,
            email: entry.user.email,
            display_name: entry.user.display_name,
            full_name: entry.user.full_name,
            is_intern: entry.user.is_intern,
            approval_group: entry.user.approval_group,
            approval_group_label: entry.user.approval_group_label,
            approval_group_keys: entry.user.approval_group_keys,
            approval_group_labels: entry.user.approval_group_labels,
            time_category_ids: entry.user.assigned_time_categories.select(&:is_active?).map(&:id),
            approval_groups: entry.user.approval_group_keys.map { |key| { key: key, label: Setting.approval_group_label_for(key) } }
          },
          time_category: entry.time_category ? {
            id: entry.time_category.id,
            key: entry.time_category.key,
            name: entry.time_category.name
          } : nil,
          created_at: entry.created_at.iso8601,
          updated_at: entry.updated_at.iso8601
        }.tap do |data|
          data[:payroll_cutoff_missed] = @missed_payroll_cutoff_ids.include?(entry.id) if @missed_payroll_cutoff_ids
          data[:pending_overtime_hours] = @pending_overtime_hours[entry.id] if @pending_overtime_hours&.key?(entry.id)
          if (review = @review_kinds&.fetch(entry.id, nil))
            data[:review_kind] = review[:review_kind]
            data[:exceptions] = review[:exceptions]
          end
        end
      end

      def calculate_summary(entries)
        # Aggregate against the filtered TimeEntry scope only. The index relation
        # eager-loads associations for serialization; leaving those eager-loads
        # in place makes Active Record apply pick()/LIMIT through join aliases and
        # can summarize only one matching row.
        aggregate_scope = entries.except(:includes, :eager_load, :preload, :order, :limit, :offset)
        row = aggregate_scope.pick(
          Arel.sql("COALESCE(SUM(time_entries.hours), 0)"),
          Arel.sql("COALESCE(SUM(time_entries.break_minutes), 0)"),
          Arel.sql("COUNT(time_entries.id)"),
          Arel.sql("COALESCE(SUM(CASE WHEN time_entries.approval_status = 'denied' THEN time_entries.hours ELSE 0 END), 0)")
        )
        total_hours, total_break_minutes, entry_count, denied_hours = row || [ 0, 0, 0, 0 ]
        {
          total_hours: total_hours.to_f,
          denied_hours: denied_hours.to_f,
          total_break_hours: (total_break_minutes.to_i / 60.0).round(2),
          entry_count: entry_count.to_i
        }
      end

      def pending_approval_filter_params
        exact_date = parse_pending_date_param(:date)
        return if performed?

        start_date = parse_pending_date_param(:start_date)
        return if performed?

        end_date = parse_pending_date_param(:end_date)
        return if performed?

        through_date = parse_pending_date_param(:through_date)
        return if performed?

        since_date = parse_pending_date_param(:since_date)
        return if performed?

        if exact_date
          start_date = exact_date
          end_date = exact_date
        end

        if start_date && end_date && end_date < start_date
          render json: { error: "end_date must be on or after start_date" }, status: :unprocessable_entity
          return
        end

        sort = params[:sort].presence || "work_date"
        sort = "work_date" unless PENDING_APPROVAL_SORTS.include?(sort)

        direction = params[:direction].to_s.downcase
        direction = "asc" unless PENDING_APPROVAL_DIRECTIONS.include?(direction)

        user_id = positive_integer_filter_param(:user_id)
        return if performed?

        time_category_id = positive_integer_filter_param(:time_category_id)
        return if performed?

        approval_type = allowed_filter_param(:approval_type, PENDING_APPROVAL_TYPES)
        return if performed?

        entry_method = allowed_filter_param(:entry_method, TimeEntry::ENTRY_METHODS)
        return if performed?

        clock_source = allowed_filter_param(:clock_source, TimeEntry::CLOCK_SOURCES)
        return if performed?

        {
          approval_group: params[:approval_group].presence,
          start_date: start_date,
          end_date: end_date,
          through_date: through_date,
          since_date: since_date,
          user_id: user_id,
          time_category_id: time_category_id,
          approval_type: approval_type,
          entry_method: entry_method,
          clock_source: clock_source,
          sort: sort,
          direction: direction
        }
      end

      def parse_pending_date_param(key)
        return nil if params[key].blank?

        Date.iso8601(params[key].to_s)
      rescue Date::Error
        render json: { error: "#{key} must be a valid ISO 8601 date (YYYY-MM-DD)" }, status: :unprocessable_entity
        nil
      end

      def positive_integer_filter_param(key)
        return nil if params[key].blank?

        value = Integer(params[key], 10)
        return value if value.positive?

        render json: { error: "#{key} must be a positive integer" }, status: :unprocessable_entity
        nil
      rescue ArgumentError
        render json: { error: "#{key} must be a positive integer" }, status: :unprocessable_entity
        nil
      end

      def allowed_filter_param(key, allowed_values)
        return nil if params[key].blank?

        value = params[key].to_s
        return value if allowed_values.include?(value)

        render json: { error: "#{key} is not supported" }, status: :unprocessable_entity
        nil
      end

      def serialize_pending_approval_filters(filters)
        filters.compact.transform_values do |value|
          value.respond_to?(:iso8601) ? value.iso8601 : value
        end
      end

      def apply_pending_approval_filters(entries, filters)
        return entries if performed?

        if filters[:start_date] && filters[:end_date]
          entries = entries.where(work_date: filters[:start_date]..filters[:end_date])
        elsif filters[:start_date]
          entries = entries.where("time_entries.work_date >= ?", filters[:start_date])
        elsif filters[:end_date]
          entries = entries.where("time_entries.work_date <= ?", filters[:end_date])
        end

        entries = entries.where("time_entries.work_date <= ?", filters[:through_date]) if filters[:through_date]
        entries = entries.where("time_entries.work_date >= ?", filters[:since_date]) if filters[:since_date]
        entries = entries.where(user_id: filters[:user_id]) if filters[:user_id]
        entries = entries.where(time_category_id: filters[:time_category_id]) if filters[:time_category_id]
        entries = entries.where(entry_method: filters[:entry_method]) if filters[:entry_method]
        entries = entries.where(clock_source: filters[:clock_source]) if filters[:clock_source]

        case filters[:approval_type]
        when "time_entry"
          entries = entries.where(approval_status: "pending")
        when "overtime"
          entries = entries.where(overtime_status: "pending")
        when "both"
          entries = entries.where(approval_status: "pending", overtime_status: "pending")
        end

        entries
      end

      def apply_pending_approval_sort(entries, sort, direction)
        dir = direction == "desc" ? :desc : :asc
        time_entries_table = TimeEntry.arel_table

        case sort
        when "created_at"
          entries.order(created_at: dir, work_date: :asc, start_time: :asc, id: :asc)
        when "employee"
          users_table = User.arel_table
          entries.joins(:user).order(
            lower_order(users_table[:last_name], dir),
            lower_order(users_table[:first_name], dir),
            lower_order(users_table[:email], dir),
            work_date: :asc,
            start_time: :asc,
            id: :asc
          )
        when "hours"
          entries.order(hours: dir, work_date: :asc, start_time: :asc, id: :asc)
        when "approval_type"
          entries.order(
            approval_type_order(time_entries_table, dir),
            work_date: :asc,
            start_time: :asc,
            id: :asc
          )
        when "category"
          categories_table = TimeCategory.arel_table
          entries.left_outer_joins(:time_category).order(
            lower_order(categories_table[:name], dir),
            work_date: :asc,
            start_time: :asc,
            id: :asc
          )
        else
          entries.order(work_date: dir, start_time: dir, created_at: dir, id: dir)
        end
      end

      def lower_order(attribute, direction)
        Arel::Nodes::NamedFunction.new("LOWER", [ attribute ]).public_send(direction)
      end

      def approval_type_order(time_entries_table, direction)
        Arel::Nodes::Case.new
          .when(time_entries_table[:approval_status].eq("pending").and(time_entries_table[:overtime_status].eq("pending"))).then(0)
          .when(time_entries_table[:approval_status].eq("pending")).then(1)
          .when(time_entries_table[:overtime_status].eq("pending")).then(2)
          .else(3)
          .public_send(direction)
      end

      def pending_approvals_summary(entries)
        scope = pending_approval_summary_scope(entries)
        row = scope.pick(
          Arel.sql("COALESCE(SUM(time_entries.hours), 0)"),
          Arel.sql("COUNT(time_entries.id)"),
          Arel.sql("MIN(time_entries.work_date)"),
          Arel.sql("MAX(time_entries.work_date)"),
          Arel.sql("SUM(CASE WHEN time_entries.approval_status = 'pending' THEN 1 ELSE 0 END)"),
          Arel.sql("SUM(CASE WHEN time_entries.overtime_status = 'pending' THEN 1 ELSE 0 END)"),
          Arel.sql("SUM(CASE WHEN time_entries.entry_method = 'manual' THEN 1 ELSE 0 END)"),
          Arel.sql("SUM(CASE WHEN time_entries.entry_method = 'clock' THEN 1 ELSE 0 END)")
        )
        total_hours, entry_count, oldest_work_date, newest_work_date, pending_time_count, pending_overtime_count, manual_count, clock_count = row || [ 0, 0, nil, nil, 0, 0, 0, 0 ]

        counts_by_date = scope.group(:work_date).order(:work_date).pluck(
          :work_date,
          Arel.sql("COUNT(time_entries.id)"),
          Arel.sql("COALESCE(SUM(time_entries.hours), 0)")
        ).map do |date, count, hours|
          { work_date: date.iso8601, count: count.to_i, hours: hours.to_f.round(2) }
        end

        {
          total_hours: total_hours.to_f.round(2),
          entry_count: entry_count.to_i,
          oldest_work_date: oldest_work_date&.iso8601,
          newest_work_date: newest_work_date&.iso8601,
          pending_time_entry_count: pending_time_count.to_i,
          pending_overtime_count: pending_overtime_count.to_i,
          manual_count: manual_count.to_i,
          clock_count: clock_count.to_i,
          counts_by_date: counts_by_date,
          counts_by_approval_group: pending_approval_counts_by_approval_group(scope)
        }
      end

      def pending_approval_counts_by_approval_group(scope)
        group_counts = scope
          .joins(user: :user_approval_groups)
          .group(UserApprovalGroup.arel_table[:approval_group])
          .count
        unassigned_count = scope
          .left_outer_joins(user: :user_approval_groups)
          .where(user_approval_groups: { id: nil })
          .count

        group_keys = (Setting.approval_group_keys + group_counts.keys.compact).uniq
        group_keys.map do |key|
          {
            key: key,
            label: Setting.approval_group_label_for(key),
            count: group_counts.fetch(key, 0).to_i
          }
        end + [ { key: "unassigned", label: "Unassigned", count: unassigned_count.to_i } ]
      end

      def pending_approval_summary_scope(entries)
        ids_scope = entries.except(:includes, :eager_load, :preload, :order, :limit, :offset).select("time_entries.id")
        TimeEntry.where(id: ids_scope)
      end

      def pending_approval_entries_scope
        entries = TimeEntry
          .preload({ user: [ :user_approval_groups, :assigned_time_categories ] }, :schedule, :approved_by, :overtime_approved_by, :time_entry_breaks, :time_category)
          .merge(AttentionQuery.waiting_scope)

        approval_group = params[:approval_group].to_s
        return entries if approval_group.blank?

        case approval_group
        when "unassigned"
          entries.left_outer_joins(user: :user_approval_groups).where(user_approval_groups: { id: nil })
        when *Setting.approval_group_keys
          entries.joins(user: :user_approval_groups).where(user_approval_groups: { approval_group: approval_group }).distinct
        else
          entries
        end
      end

      def approval_reasons_for(entry)
        reasons = []
        if entry.needs_administrator_correction?
          reasons << { key: "administrator_correction", label: "Needs administrator correction: clock spans 24 hours or more" }
        end
        note = entry.approval_note.to_s.downcase

        if entry.approval_status == "pending"
          if entry.user.supervisor?
            reasons << { key: "own_time", label: TimeClockService::SUPERVISOR_OWN_TIME_NOTE }
          end

          if note.include?("corrected clock-out")
            reasons << { key: "corrected_clock_out", label: "Corrected clock-out" }
          end

          if note.include?("employee edited")
            reasons << { key: "employee_edited", label: "Employee edited" }
          end

          if entry.manual_entry?
            reasons << { key: "manual_entry", label: "Manual entry" }
          elsif entry.clock_entry? && (entry.schedule_id.blank? || note.include?("without a schedule"))
            reasons << { key: "unscheduled_clock", label: "Unscheduled clock" }
          elsif reasons.empty?
            reasons << { key: "time_review", label: "Needs time review" }
          end
        end

        reasons << { key: "overtime", label: "Overtime" } if entry.overtime_status == "pending"
        reasons << { key: "admin_override", label: "Admin override" } if entry.admin_override?

        reasons.uniq { |reason| reason[:key] }
      end

      def clock_location_params
        location = params[:location]
        return {} unless location.respond_to?(:permit)

        location.permit(:latitude, :longitude, :accuracy_meters).to_h.symbolize_keys
      end

      def append_review_note(existing_note, actor_kind: :employee)
        review_note = if actor_kind == :admin
          "Admin corrected payroll details — awaiting explicit approval"
        else
          "Employee edited time entry — awaiting admin review"
        end
        return review_note if existing_note.blank?
        return existing_note if existing_note.include?(review_note)

        "#{existing_note}\n\n#{review_note}"
      end
    end
  end
end
