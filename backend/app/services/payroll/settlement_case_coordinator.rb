# frozen_string_literal: true

module Payroll
  class SettlementCaseCoordinator
    AUTO_ROUTE_REASONS = (PayrollBatchExclusion::CARRYOVER_REASONS + %w[changed_after_cutoff deleted_after_cutoff]).freeze
    DEFAULT_RECONCILIATION_LOOKBACK_DAYS = 62
    # Recorded on every routing event, so a reopen can tell AIRE's own routing
    # from a person's decision without trusting the reason text.
    AUTOMATIC_ROUTING = "automatic"
    MANUAL_ROUTING = "manual"

    class << self
      def prepare_for_period!(period)
        LegacyHistoryCaseReview.call
        route_open_cases_to_period!(period)
      end

      def sync_finalized_periods!
        begin
          ManualBatchCorrectionReview.call
          LegacyHistoryCaseReview.call
        rescue StandardError => e
          manual_review_error = e
          Rails.logger.error("Manual batch correction review failed: #{e.class}: #{e.message}")
          Rails.error.report(e, handled: true, severity: :error, context: { operation: "manual_batch_correction_review" })
        end
        reconciliation_scope.includes(:payroll_batch).find_each do |period|
          begin
            release_error = nil
            PayrollCalendarPeriod.transaction(requires_new: true) do
              # Payroll::LockReopen needs this lock too, so a reopen either
              # finished before this check (and the period is skipped) or waits
              # until this period's reconciliation commits.
              ActiveRecord::Base.connection.execute("SELECT pg_advisory_xact_lock(#{BatchFinalizer::ADVISORY_LOCK_KEY})")
              next unless still_finalized?(period)

              record_missing_exclusion_cases!(period)
              record_post_cutoff_deletions!(period)
              record_post_cutoff_entries!(period)
              # A genuinely uncovered reservation still fails closed, but must
              # not skip other reconciliation work for this frozen calendar.
              # Its own savepoint keeps the cases recorded above when it fails.
              begin
                PayrollCalendarPeriod.transaction(requires_new: true) do
                  ManualReservationRelease.record_for_period!(period: period, batch: period.payroll_batch)
                end
              rescue StandardError => e
                release_error = e
                next
              end
              PayrollSettlementReconciliation.create_or_find_by!(payroll_calendar_period: period) do |marker|
                marker.reconciled_at = Time.current
              end
            end
            raise release_error if release_error
          rescue StandardError => e
            report_reconciliation_failure(period, e)
          end
        end
        raise manual_review_error if manual_review_error
      end

      def finalize_period!(period:, batch:, actor:)
        targeted = PayrollSettlementCase.active.where(target_payroll_calendar_period: period).lock.to_a
        included_ids = batch.payroll_batch_entries.distinct.pluck(:source_time_entry_id)
        excluded_ids = batch.payroll_batch_exclusions.distinct.pluck(:source_time_entry_id)

        targeted.each do |settlement_case|
          if included_ids.include?(settlement_case.source_time_entry_id)
            transition!(
              settlement_case,
              status: "in_payroll",
              included_payroll_batch: batch,
              event_type: "included",
              actor: actor,
              metadata: { payroll_batch_id: batch.public_id }
            )
          elsif excluded_ids.include?(settlement_case.source_time_entry_id)
            transition!(
              settlement_case,
              status: "superseded",
              resolved_at: Time.current,
              event_type: "superseded",
              actor: actor,
              metadata: { payroll_batch_id: batch.public_id, reason: "held_again_at_target_cutoff", routing_source: AUTOMATIC_ROUTING }
            )
          else
            transition!(
              settlement_case,
              status: "open",
              destination_kind: "unassigned",
              target_payroll_calendar_period: nil,
              target_external_pay_period_id: nil,
              action_due_on: period.pay_date,
              event_type: "rerouted",
              actor: actor,
              metadata: { payroll_batch_id: batch.public_id, reason: "no_settlement_delta_at_target_cutoff", routing_source: AUTOMATIC_ROUTING }
            )
          end
        end

        ManualReservationRelease.record_for_period!(period: period, batch: batch, actor: actor)

        batch.payroll_batch_exclusions.order(:id).each do |exclusion|
          superseded = targeted.find { |settlement_case| settlement_case.source_time_entry_id == exclusion.source_time_entry_id }
          create_for_exclusion!(period: period, batch: batch, exclusion: exclusion, actor: actor, supersedes_case: superseded)
        end
      end

      def route_open_cases_to_period!(period)
        return unless routable_regular_period?(period)
        return if PeriodOwnershipFence.period_fenced?(period: period, lock: "FOR SHARE")

        PayrollSettlementCase
          .where(status: "open", destination_kind: "unassigned", origin_reason: AUTO_ROUTE_REASONS)
          .joins(:origin_payroll_batch)
          .where("payroll_batches.end_date < ?", period.start_date)
          .lock
          .find_each do |settlement_case|
            routing_event = settlement_case.payroll_settlement_case_events.where(event_type: %w[routed rerouted]).reorder(:id).last
            opening_event = settlement_case.payroll_settlement_case_events.where(event_type: "opened").reorder(:id).last
            next if !routing_event && opening_event&.metadata&.fetch("requires_explicit_routing", false)
            next if routing_event&.metadata&.fetch("requires_explicit_routing", false)

            route_to_period!(settlement_case, period: period, actor: nil, reason: "Next published regular payroll")
          end
      end

      def reopen_attestation_cases!(attestation:, actor:, reason:)
        entry = TimeEntry.find_by(id: attestation.time_entry_id)
        if entry
          relevant_periods_for(entry, previous_work_date: attestation.work_date).each do |period|
            next if PayrollSettlementCase.exists?(origin_payroll_batch: period.payroll_batch, source_time_entry_id: entry.id)
            next if period.payroll_batch.payroll_batch_entries.exists?(source_time_entry_id: entry.id)

            held_case = create_case!(
              period: period, origin_batch: period.payroll_batch, source_time_entry_id: entry.id,
              source_time_entry_version: entry.lock_version, source_user_id: entry.user_id,
              source_user_uuid: entry.user&.payroll_integration_uuid, reason: "pending_payment_attestation",
              work_date: attestation.work_date, held_hours: entry.hours.to_d, source_snapshot: snapshot_for(entry), actor: actor
            )
            if held_case&.status == "open" && held_case.origin_reason == "pending_payment_attestation"
              supersede_attestation_case!(held_case, attestation, actor)
            end
          end
        end
        PayrollSettlementCase.where(status: "superseded", source_time_entry_id: attestation.time_entry_id)
          .lock.find_each do |settlement_case|
          closing_event = settlement_case.payroll_settlement_case_events.reorder(:id).last
          next unless closing_event&.event_type == "superseded" &&
            closing_event.metadata["payment_attestation_id"].to_s == attestation.id.to_s
          next if PayrollSettlementCase.active.exists?(
            origin_payroll_batch: settlement_case.origin_payroll_batch,
            source_time_entry_id: attestation.time_entry_id
          )

          require_explicit_attestation_review!(settlement_case, attestation, actor, reason)
        end
      end

      def resolve_attestation_cases!(attestation:, actor:)
        recorder = ManualAllocationRecorder.new(actor: actor)
        PayrollSettlementCase.where(status: "superseded", source_time_entry_id: attestation.time_entry_id).lock.each do |settlement_case|
          closing = settlement_case.payroll_settlement_case_events.reorder(:id).last
          next unless closing&.event_type == "superseded" &&
            closing.metadata["payment_attestation_id"].to_s == attestation.id.to_s

          recorder.settle_reported_payment_case!(attestation: attestation, settlement_case: settlement_case)
        end
      end

      def record_entry!(entry, previous_work_date: nil, actor: nil, actor_id: nil)
        return if PayrollPaymentAttestation.pending_evidence.exists?(time_entry_id: entry.id)

        resolved_actor = actor || User.find_by(id: actor_id) || Current.user
        relevant_periods_for(entry, previous_work_date: previous_work_date).each do |period|
          next unless entry.created_at > period.snapshot_cutoff_at || entry.updated_at > period.snapshot_cutoff_at
          next if PayrollSettlementCase.active.exists?(origin_payroll_batch: period.payroll_batch, source_time_entry_id: entry.id)

          represented = period.payroll_batch.payroll_batch_entries.where(source_time_entry_id: entry.id).sum(:total_hours)
          reason = entry.created_at > period.snapshot_cutoff_at && represented.zero? ? "created_after_cutoff" : "changed_after_cutoff"
          held_hours = if reason == "changed_after_cutoff"
            current_payable_hours = if entry.work_date.in?(period.start_date..period.end_date) && entry.counts_toward_hours?
              entry.hours.to_d
            else
              0.to_d
            end
            (current_payable_hours - represented.to_d).abs
          else
            entry.hours.to_d
          end
          create_case!(
            period: period,
            origin_batch: period.payroll_batch,
            source_time_entry_id: entry.id,
            source_time_entry_version: entry.lock_version,
            source_user_id: entry.user_id,
            source_user_uuid: entry.user&.payroll_integration_uuid,
            reason: reason,
            work_date: entry.work_date,
            held_hours: held_hours,
            source_snapshot: snapshot_for(entry),
            actor: resolved_actor
          )
        end
      end

      def record_deletion!(entry, actor:)
        relevant_periods_for(entry, previous_work_date: nil).each do |period|
          next unless period.payroll_batch.payroll_batch_entries.exists?(source_time_entry_id: entry.id)

          previous_case = PayrollSettlementCase.active.find_by(
            origin_payroll_batch: period.payroll_batch,
            source_time_entry_id: entry.id
          )
          if previous_case
            transition!(
              previous_case,
              status: "superseded",
              resolved_at: Time.current,
              event_type: "superseded",
              actor: actor,
              metadata: { reason: "source_time_entry_deleted" }
            )
          end
          represented = period.payroll_batch.payroll_batch_entries.where(source_time_entry_id: entry.id).sum(:total_hours).abs
          create_case!(
            period: period,
            origin_batch: period.payroll_batch,
            source_time_entry_id: entry.id,
            source_time_entry_version: entry.lock_version,
            source_user_id: entry.user_id,
            source_user_uuid: entry.user&.payroll_integration_uuid,
            reason: "deleted_after_cutoff",
            work_date: entry.work_date,
            held_hours: represented,
            source_snapshot: snapshot_for(entry),
            actor: actor,
            supersedes_case: previous_case
          )
        end
      end

      def transition!(settlement_case, status:, event_type:, actor:, metadata: {}, occurred_at: Time.current, **attributes)
        from_status = settlement_case.status
        settlement_case.update!(attributes.merge(status: status))
        settlement_case.payroll_settlement_case_events.create!(
          event_id: SecureRandom.uuid,
          actor: actor,
          actor_payroll_integration_uuid: actor&.payroll_integration_uuid,
          event_type: event_type,
          from_status: from_status,
          to_status: settlement_case.status,
          occurred_at: occurred_at,
          metadata: metadata
        )
        settlement_case
      end

      def route_to_period!(settlement_case, period:, actor:, reason:)
        transition!(
          settlement_case,
          status: "scheduled",
          destination_kind: "regular",
          target_payroll_calendar_period: period,
          target_external_pay_period_id: period.external_pay_period_id,
          action_due_on: period.pay_date,
          resolution_note: reason,
          event_type: settlement_case.destination_kind == "unassigned" ? "routed" : "rerouted",
          actor: actor,
          metadata: {
            destination_kind: "regular",
            target_external_pay_period_id: period.external_pay_period_id,
            reason: reason,
            routing_source: AUTOMATIC_ROUTING
          }
        )
      end

      private

      def record_missing_exclusion_cases!(period)
        period.payroll_batch.payroll_batch_exclusions.includes(:payroll_batch).find_each do |exclusion|
          create_for_exclusion!(period: period, batch: period.payroll_batch, exclusion: exclusion, actor: nil)
        end
      end

      def record_post_cutoff_entries!(period)
        TimeEntry
          .joins(:user)
          .merge(User.staff)
          .where(work_date: period.start_date..period.end_date)
          .where("time_entries.created_at > :cutoff OR time_entries.updated_at > :cutoff", cutoff: period.snapshot_cutoff_at)
          .includes(:user, :time_category)
          .find_each { |entry| record_entry!(entry) }
      end

      def record_post_cutoff_deletions!(period)
        represented_ids = period.payroll_batch.payroll_batch_entries.select(:source_time_entry_id)
        PayrollTimeEntryRevision
          .where(deleted: true, source_time_entry_id: represented_ids)
          .where("recorded_at > ?", period.snapshot_cutoff_at)
          .order(:source_time_entry_id, :recorded_at, :id)
          .find_each do |revision|
            next if PayrollSettlementCase.exists?(
              origin_payroll_batch: period.payroll_batch,
              source_time_entry_id: revision.source_time_entry_id,
              origin_reason: "deleted_after_cutoff"
            )

            prior_rows = period.payroll_batch.payroll_batch_entries
              .where(source_time_entry_id: revision.source_time_entry_id)
            represented = prior_rows.sum(:total_hours).abs
            next if represented.zero?

            previous_case = PayrollSettlementCase.active.find_by(
              origin_payroll_batch: period.payroll_batch,
              source_time_entry_id: revision.source_time_entry_id
            )
            if previous_case
              transition!(
                previous_case,
                status: "superseded",
                resolved_at: revision.recorded_at,
                event_type: "superseded",
                actor: nil,
                occurred_at: revision.recorded_at,
                metadata: { reason: "source_time_entry_deleted" }
              )
            end
            prior_snapshot = prior_rows.order(:id).last&.snapshot || {}
            create_case!(
              period: period,
              origin_batch: period.payroll_batch,
              source_time_entry_id: revision.source_time_entry_id,
              source_time_entry_version: revision.source_version,
              source_user_id: revision.source_user_id,
              source_user_uuid: prior_snapshot["user_uuid"] || revision.snapshot.dig("user", "payroll_integration_uuid"),
              reason: "deleted_after_cutoff",
              work_date: revision.source_work_date,
              held_hours: represented,
              source_snapshot: prior_snapshot.merge("deleted_after_cutoff" => true),
              actor: nil,
              supersedes_case: previous_case
            )
          end
      end

      def require_explicit_attestation_review!(settlement_case, attestation, actor, reason)
        # Releasing an evidence hold is not a payment decision or permission
        # to reuse its old target. The administrator must review the current
        # source and explicitly choose an unlocked destination.
        current_entry = TimeEntry.find_by(id: attestation.time_entry_id)
        transition!(
          settlement_case,
          status: "open", destination_kind: "unassigned",
          target_payroll_calendar_period: nil, target_external_pay_period_id: nil,
          included_payroll_batch: nil, resolved_at: nil, assigned_to: actor,
          action_due_on: attestation.retracted_at.in_time_zone("Pacific/Guam").to_date,
          resolution_note: "Review current source identity, hours and approvals before routing. #{reason}",
          event_type: "rerouted", actor: actor, occurred_at: attestation.retracted_at,
          metadata: {
            reason: "payment_attestation_retracted", retraction_reason: reason,
            payment_attestation_id: attestation.id, requires_explicit_routing: true,
            source_review_required: true,
            attested_source_time_entry_version: attestation.source_time_entry_version,
            current_source_time_entry_version: current_entry&.lock_version,
            current_source_user_uuid: current_entry&.user&.payroll_integration_uuid
          }
        )
      end

      def create_for_exclusion!(period:, batch:, exclusion:, actor:, supersedes_case: nil)
        return if exclusion.reason != "pending_payment_attestation" && PayrollPaymentAttestation.pending_evidence.exists?(time_entry_id: exclusion.source_time_entry_id)

        existing = PayrollSettlementCase.find_by(origin_payroll_batch_exclusion: exclusion)
        return existing if existing

        snapshot = exclusion.snapshot || {}
        settlement_case = create_case!(
          period: period,
          origin_batch: batch,
          exclusion: exclusion,
          supersedes_case: supersedes_case,
          source_time_entry_id: exclusion.source_time_entry_id,
          source_time_entry_version: TimeEntry.where(id: exclusion.source_time_entry_id).pick(:lock_version).to_i,
          source_user_id: exclusion.source_user_id,
          source_user_uuid: exclusion.source_user_uuid || snapshot["user_uuid"],
          reason: exclusion.reason,
          work_date: snapshot["work_date"] || period.start_date,
          held_hours: exclusion.held_total_hours,
          source_snapshot: snapshot,
          actor: actor
        )
        return nil unless settlement_case

        attestation = PayrollPaymentAttestation.blocking_at(period.snapshot_cutoff_at).order(id: :desc).find_by(time_entry_id: exclusion.source_time_entry_id)
        if attestation&.status == "pending_evidence"
          supersede_attestation_case!(settlement_case, attestation, actor)
        elsif attestation&.status == "retracted"
          require_explicit_attestation_review!(settlement_case, attestation, attestation.retracted_by, attestation.retraction_reason)
        elsif attestation&.status == "resolved"
          ManualAllocationRecorder.new(actor: attestation.resolved_by).settle_reported_payment_case!(
            attestation: attestation, settlement_case: settlement_case)
        end
        settlement_case
      rescue ActiveRecord::RecordNotUnique
        PayrollSettlementCase.find_by!(origin_payroll_batch_exclusion: exclusion)
      end

      def supersede_attestation_case!(settlement_case, attestation, actor)
        transition!(settlement_case, status: "superseded", resolved_at: Time.current, event_type: "superseded", actor: actor,
                    metadata: { reason: "owner_payment_attestation_pending_evidence", payment_attestation_id: attestation.id })
      end

      def create_case!(period:, origin_batch:, source_time_entry_id:, source_time_entry_version:, source_user_id:, source_user_uuid:, reason:, work_date:,
                       held_hours:, source_snapshot:, actor:, exclusion: nil, supersedes_case: nil)
        settlement_case = nil
        PayrollSettlementCase.transaction(requires_new: true) do
          # Reconciliation and the capture job read the period before this point. Payroll::LockReopen
          # holds this batch row FOR UPDATE while it closes the batch's cases, so this waits for a reopen
          # in progress and then skips a batch it replaced.
          next unless live_origin_batch?(origin_batch)

          settlement_case = PayrollSettlementCase.create!(
            source_time_entry_id: source_time_entry_id,
            source_time_entry_version: source_time_entry_version,
            source_user_id: source_user_id,
            source_user_uuid: source_user_uuid,
            origin_payroll_batch: origin_batch,
            origin_payroll_batch_exclusion: exclusion,
            supersedes_case: supersedes_case,
            origin_reason: reason,
            original_work_date: work_date,
            held_total_hours: held_hours,
            action_due_on: period.pay_date,
            source_snapshot: source_snapshot
          )
          settlement_case.payroll_settlement_case_events.create!(
            event_id: SecureRandom.uuid,
            actor: actor,
            actor_payroll_integration_uuid: actor&.payroll_integration_uuid,
            event_type: "opened",
            to_status: "open",
            occurred_at: Time.current,
            metadata: { origin_reason: reason, origin_payroll_batch_id: origin_batch.public_id }
          )
          next_period = next_regular_period(period)
          # A native-owned (or boundary-spanning) successor is one AIRE can never finalize,
          # so the case stays open and unassigned until a verified release or explicit routing.
          if next_period && AUTO_ROUTE_REASONS.include?(reason) &&
             !PeriodOwnershipFence.period_fenced?(period: next_period, lock: "FOR SHARE")
            route_to_period!(settlement_case, period: next_period, actor: actor, reason: "Next published regular payroll")
          end
        end
        settlement_case
      rescue ActiveRecord::RecordNotUnique
        scope = PayrollSettlementCase.where(
          origin_payroll_batch: origin_batch,
          source_time_entry_id: source_time_entry_id,
          origin_reason: reason
        )
        active_case = PayrollSettlementCase.active.find_by(
          origin_payroll_batch: origin_batch,
          source_time_entry_id: source_time_entry_id
        )
        return active_case if active_case

        scope = exclusion ? scope.where(origin_payroll_batch_exclusion: exclusion) : scope.where(source_time_entry_version: source_time_entry_version)
        scope.take!
      end

      def still_finalized?(period)
        current = PayrollCalendarPeriod.where(id: period.id).pick(:status, :payroll_batch_id)
        current == [ "finalized", period.payroll_batch_id ] &&
          !PayrollBatchSupersession.exists?(payroll_batch_id: period.payroll_batch_id)
      end

      # The FOR SHARE read only waits for a reopen that holds the batch row;
      # liveness is the supersession row (the foreign key keeps the batch).
      def live_origin_batch?(batch)
        PayrollBatch.lock("FOR SHARE").where(id: batch.id).pick(:id)
        !PayrollBatchSupersession.exists?(payroll_batch_id: batch.id)
      end

      def reconciliation_scope
        lookback_start = BusinessDate.today - reconciliation_lookback_days.days
        PayrollCalendarPeriod
          .where(status: "finalized")
          .left_outer_joins(:payroll_settlement_reconciliation)
          .where(
            "payroll_settlement_reconciliations.id IS NULL OR payroll_calendar_periods.end_date >= ?",
            lookback_start
          )
      end

      def reconciliation_lookback_days
        Integer(ENV.fetch("PAYROLL_SETTLEMENT_RECONCILIATION_LOOKBACK_DAYS", DEFAULT_RECONCILIATION_LOOKBACK_DAYS.to_s), 10)
          .clamp(1, 366)
      rescue ArgumentError
        DEFAULT_RECONCILIATION_LOOKBACK_DAYS
      end

      def report_reconciliation_failure(period, error)
        Rails.error.report(
          error,
          handled: true,
          severity: :warning,
          context: { payroll_calendar_period_id: period.external_pay_period_id, operation: "settlement_case_reconciliation" }
        )
        AuditLog.record!(
          action: "payroll_settlement_cases.reconciliation_failed",
          actor: nil,
          actor_kind: "system",
          source: "system",
          event_category: "payroll",
          outcome: "failed",
          auditable: period,
          metadata: { error_class: error.class.name, error: error.message.to_s.truncate(500) }
        )
      rescue StandardError => reporting_error
        Rails.logger.error("Payroll settlement reconciliation reporting failed: #{reporting_error.class}: #{reporting_error.message}")
      end

      def next_regular_period(period)
        PayrollCalendarPeriod
          .where("status = 'scheduled' OR (status = 'failed' AND next_finalization_attempt_at IS NOT NULL)")
          .where("start_date > ?", period.end_date)
          .order(:start_date, :id)
          .first
      end

      def routable_regular_period?(period)
        period.status == "scheduled" || (period.status == "failed" && period.next_finalization_attempt_at.present?)
      end

      def relevant_periods_for(entry, previous_work_date:)
        dates = [ entry.work_date, previous_work_date ].compact.uniq
        period_ids = dates.flat_map do |date|
          PayrollCalendarPeriod
            .where(status: "finalized")
            .where("start_date <= ? AND end_date >= ?", date, date)
            .pluck(:id)
        end
        represented_batch_ids = PayrollBatchEntry.effective.where(source_time_entry_id: entry.id).pluck(:payroll_batch_id)
        represented_batch_ids.concat(PayrollBatchExclusion.live.where(source_time_entry_id: entry.id).pluck(:payroll_batch_id))
        period_ids.concat(PayrollCalendarPeriod.where(status: "finalized", payroll_batch_id: represented_batch_ids).pluck(:id))
        PayrollCalendarPeriod
          .where(id: period_ids.uniq)
          .includes(payroll_batch: [ :payroll_batch_entries, :payroll_batch_exclusions ])
      end

      def snapshot_for(entry)
        {
          "employee_name" => entry.user&.full_name,
          "employee_email" => entry.user&.email,
          "user_uuid" => entry.user&.payroll_integration_uuid,
          "work_date" => entry.work_date.iso8601,
          "hours" => entry.hours.to_f,
          "time_category" => entry.time_category && {
            "id" => entry.time_category.id,
            "key" => entry.time_category.key,
            "name" => entry.time_category.name
          }
        }.compact
      end
    end
  end
end
