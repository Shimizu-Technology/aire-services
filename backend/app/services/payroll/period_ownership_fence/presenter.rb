# frozen_string_literal: true

module Payroll
  module PeriodOwnershipFence
    # Serializes the AIRE period ownership fence state, inventory, and recent events.
    module Presenter
      RECENT_EVENTS_LIMIT = 20

      module_function

      # Pass `fence:` to render a transition's own result instead of re-reading
      # the singleton row. Everything else is read in one REPEATABLE READ
      # snapshot so a release committing mid-read cannot pair an old fence
      # generation with a newer event.
      def show(now: Time.current, fence: :load)
        snapshot do
          fence = PeriodOwnershipFence.fence_for if fence == :load
          events = PayrollPeriodOwnershipFenceEvent.recent.limit(RECENT_EVENTS_LIMIT).includes(:actor_user).to_a

          {
            contract_version: CONTRACT_VERSION,
            source_key: SOURCE_KEY,
            configured: fence.present?,
            fence: fence ? serialize_fence(fence) : nil,
            inventory: fence ? Inventory.snapshot(native_effective_on: fence.native_effective_on, now: now) : nil,
            post_boundary_time_entries: fence ? Inventory.post_boundary_time_entries_count(fence.native_effective_on) : nil,
            recent_events: events.map { |event| serialize_event(event) }
          }
        end
      end

      # PostgreSQL rejects an isolation change inside an open transaction, so a
      # caller that already holds one keeps the snapshot it chose.
      def snapshot(&block)
        return yield if ActiveRecord::Base.connection.transaction_open?

        ActiveRecord::Base.transaction(isolation: :repeatable_read, &block)
      end

      def inventory(native_effective_on: nil, precreated_drafts: 0, now: Time.current)
        snapshot { inventory_snapshot(native_effective_on: native_effective_on, precreated_drafts: precreated_drafts, now: now) }
      end

      def inventory_snapshot(native_effective_on:, precreated_drafts:, now:)
        fence = PeriodOwnershipFence.fence_for
        effective_on = if native_effective_on.present?
          parse_date!(native_effective_on)
        elsif fence
          fence.native_effective_on
        else
          raise Error.new("invalid_effective_date", "Provide native_effective_on (YYYY-MM-DD) when no fence exists yet.")
        end

        counts = Inventory.snapshot(native_effective_on: effective_on, precreated_drafts: precreated_drafts.to_i, now: now)
        {
          contract_version: CONTRACT_VERSION,
          source_key: SOURCE_KEY,
          native_effective_on: effective_on.iso8601,
          in_flight: counts,
          post_boundary_time_entries: Inventory.post_boundary_time_entries_count(effective_on),
          boundary_spanning_periods: Inventory.boundary_spanning_periods(effective_on)
        }
      end

      def serialize_fence(fence)
        {
          id: fence.id,
          source_key: fence.source_key,
          source_connection_uuid: fence.source_connection_uuid,
          state: fence.state,
          enforcing: fence.enforcing?,
          native_effective_on: fence.native_effective_on.iso8601,
          activation_generation: fence.activation_generation,
          fence_nonce: fence.fence_nonce,
          fenced_at: fence.fenced_at&.utc&.iso8601,
          accounted_at: fence.accounted_at&.utc&.iso8601,
          proof_checksum: fence.proof_checksum,
          in_flight_accounting: fence.in_flight_accounting,
          released_at: fence.released_at&.utc&.iso8601,
          release_checksum: fence.release_checksum,
          updated_at: fence.updated_at&.utc&.iso8601
        }
      end

      def serialize_event(event)
        {
          id: event.id,
          event_type: event.event_type,
          outcome: event.outcome,
          refusal_code: event.refusal_code,
          from_state: event.from_state,
          to_state: event.to_state,
          source_connection_uuid: event.source_connection_uuid,
          activation_generation: event.activation_generation,
          native_effective_on: event.native_effective_on&.iso8601,
          request_id: event.request_id,
          proof_checksum: event.proof_checksum,
          in_flight_inventory: event.in_flight_inventory,
          reason: event.reason,
          actor: event.actor_user && { id: event.actor_user.id, name: event.actor_user.full_name, role: event.actor_user.role },
          created_at: event.created_at.utc.iso8601
        }
      end

      def parse_date!(raw)
        text = raw.to_s
        raise Date::Error unless text.match?(/\A\d{4}-\d{2}-\d{2}\z/)

        Date.iso8601(text)
      rescue Date::Error
        raise Error.new("invalid_effective_date", "native_effective_on must use YYYY-MM-DD.")
      end
    end
  end
end
