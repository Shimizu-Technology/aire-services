SET statement_timeout = 0;
SET lock_timeout = 0;
SET idle_in_transaction_session_timeout = 0;
SET client_encoding = 'UTF8';
SET standard_conforming_strings = on;
SELECT pg_catalog.set_config('search_path', '', false);
SET check_function_bodies = false;
SET xmloption = content;
SET client_min_messages = warning;
SET row_security = off;

--
-- Name: pg_trgm; Type: EXTENSION; Schema: -; Owner: -
--

CREATE EXTENSION IF NOT EXISTS pg_trgm WITH SCHEMA public;


--
-- Name: EXTENSION pg_trgm; Type: COMMENT; Schema: -; Owner: -
--

COMMENT ON EXTENSION pg_trgm IS 'text similarity measurement and index searching based on trigrams';


--
-- Name: capture_payroll_break_revision(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.capture_payroll_break_revision() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
  -- Touching the source creates a new immutable entry+break snapshot at
  -- the database clock, including break-only inserts/updates/deletes.
  -- Rails timestamp-without-time-zone columns store UTC instants even
  -- when a direct SQL writer changes the session TimeZone.
  IF TG_OP <> 'INSERT' THEN
    UPDATE time_entries SET updated_at = (clock_timestamp() AT TIME ZONE 'UTC'), lock_version = lock_version + 1 WHERE id = OLD.time_entry_id;
  END IF;
  IF TG_OP = 'INSERT' OR (TG_OP = 'UPDATE' AND NEW.time_entry_id <> OLD.time_entry_id) THEN
    UPDATE time_entries SET updated_at = (clock_timestamp() AT TIME ZONE 'UTC'), lock_version = lock_version + 1 WHERE id = NEW.time_entry_id;
  END IF;
  RETURN NULL;
END;
$$;


--
-- Name: capture_payroll_manual_allocation_revision(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.capture_payroll_manual_allocation_revision() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
  INSERT INTO payroll_manual_allocation_revisions
    (payroll_manual_allocation_id, source_time_entry_id, recorded_at, snapshot)
  VALUES (NEW.id, NEW.time_entry_id, (clock_timestamp() AT TIME ZONE 'UTC'), to_jsonb(NEW));
  RETURN NEW;
END;
$$;


--
-- Name: capture_payroll_time_entry_revision(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.capture_payroll_time_entry_revision() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
DECLARE
  source_row time_entries%ROWTYPE;
  source_deleted boolean;
BEGIN
  IF TG_OP = 'DELETE' THEN
    source_row := OLD;
    source_deleted := TRUE;
  ELSE
    source_row := NEW;
    source_deleted := FALSE;
  END IF;

  INSERT INTO payroll_time_entry_revisions (
    source_time_entry_id,
    source_version,
    source_user_id,
    source_work_date,
    deleted,
    recorded_at,
    snapshot
  )
  SELECT
    source_row.id,
    source_row.lock_version,
    source_row.user_id,
    source_row.work_date,
    source_deleted,
    (clock_timestamp() AT TIME ZONE 'UTC'),
    jsonb_build_object(
      'time_entry', to_jsonb(source_row),
      'breaks', COALESCE((SELECT jsonb_agg(to_jsonb(b) ORDER BY b.start_time, b.id) FROM time_entry_breaks b WHERE b.time_entry_id = source_row.id), '[]'::jsonb),
      'user', jsonb_build_object(
        'id', users.id,
        'payroll_integration_uuid', users.payroll_integration_uuid,
        'first_name', users.first_name,
        'last_name', users.last_name,
        'email', users.email,
        'role', users.role
      ),
      'time_category', CASE
        WHEN time_categories.id IS NULL THEN NULL
        ELSE jsonb_build_object(
          'id', time_categories.id,
          'key', time_categories.key,
          'name', time_categories.name
        )
      END
    )
  FROM users
  LEFT JOIN time_categories ON time_categories.id = source_row.time_category_id
  WHERE users.id = source_row.user_id;

  IF TG_OP = 'DELETE' THEN
    RETURN OLD;
  END IF;
  RETURN NEW;
END;
$$;


--
-- Name: limit_payroll_batch_supersessions_per_period(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.limit_payroll_batch_supersessions_per_period() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
  PERFORM 1 FROM payroll_calendar_periods WHERE id = NEW.payroll_calendar_period_id FOR UPDATE;
  IF (SELECT count(*) FROM payroll_batch_supersessions s WHERE s.payroll_calendar_period_id = NEW.payroll_calendar_period_id) >= 2 THEN
    RAISE EXCEPTION 'payroll calendar period % was already reopened twice', NEW.payroll_calendar_period_id;
  END IF;
  RETURN NEW;
END;
$$;


--
-- Name: protect_audit_logs_from_mutation(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.protect_audit_logs_from_mutation() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
  IF TG_OP = 'DELETE' THEN
    RAISE EXCEPTION 'audit logs are append-only';
  END IF;

  IF NEW.user_id IS NULL
     AND OLD.user_id IS NOT NULL
     AND (to_jsonb(NEW) - 'user_id') = (to_jsonb(OLD) - 'user_id') THEN
    RETURN NEW;
  END IF;

  RAISE EXCEPTION 'audit logs are append-only';
END;
$$;


--
-- Name: protect_finalized_payroll_records(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.protect_finalized_payroll_records() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
  IF TG_TABLE_NAME = 'payroll_batches' AND TG_OP = 'UPDATE' THEN
    IF (to_jsonb(NEW)->>'finalized_by_id') IS NULL
       AND (to_jsonb(OLD)->>'finalized_by_id') IS NOT NULL
       AND (to_jsonb(NEW) - 'finalized_by_id') = (to_jsonb(OLD) - 'finalized_by_id') THEN
      RETURN NEW;
    END IF;
  END IF;

  RAISE EXCEPTION 'finalized payroll records are append-only';
END;
$$;


--
-- Name: protect_payroll_calendar_lock_mode(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.protect_payroll_calendar_lock_mode() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
  IF NEW.lock_mode IS DISTINCT FROM OLD.lock_mode
    OR NEW.cutoff_enforcement_starts_on IS DISTINCT FROM OLD.cutoff_enforcement_starts_on THEN
    RAISE EXCEPTION 'published payroll calendar lock mode and activation are immutable';
  END IF;
  RETURN NEW;
END;
$$;


--
-- Name: protect_payroll_calendar_period_after_cutoff(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.protect_payroll_calendar_period_after_cutoff() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
  IF TG_OP = 'DELETE' THEN
    RAISE EXCEPTION 'payroll calendar periods cannot be deleted';
  END IF;

  -- A superseded batch never becomes a period's batch again.
  IF NEW.payroll_batch_id IS NOT NULL
     AND NEW.payroll_batch_id IS DISTINCT FROM OLD.payroll_batch_id
     AND EXISTS (SELECT 1 FROM payroll_batch_supersessions s WHERE s.payroll_batch_id = NEW.payroll_batch_id) THEN
    RAISE EXCEPTION 'a superseded payroll batch cannot be attached to a period';
  END IF;

  IF OLD.status = 'finalized' THEN
    -- The only way out of finalized: an audited lock reopen that
    -- supersedes this period's batch in the same transaction, keeps the
    -- period's identity and dates, and sets a later, future cutoff.
    IF NEW.status = 'scheduled'
       AND NEW.payroll_batch_id IS NULL
       AND NEW.finalized_at IS NULL
       AND OLD.payroll_batch_id IS NOT NULL
       AND NEW.schedule_version > OLD.schedule_version
       AND NEW.cutoff_at > (CURRENT_TIMESTAMP AT TIME ZONE 'UTC')
       AND NEW.external_pay_period_id IS NOT DISTINCT FROM OLD.external_pay_period_id
           AND NEW.start_date IS NOT DISTINCT FROM OLD.start_date
           AND NEW.end_date IS NOT DISTINCT FROM OLD.end_date
           AND NEW.pay_date IS NOT DISTINCT FROM OLD.pay_date
           AND NEW.time_zone IS NOT DISTINCT FROM OLD.time_zone
           AND NEW.cutoff_days_before IS NOT DISTINCT FROM OLD.cutoff_days_before
           AND NEW.schema_version IS NOT DISTINCT FROM OLD.schema_version
           AND NEW.cutoff_rule IS NOT DISTINCT FROM OLD.cutoff_rule
           AND NEW.cutoff_days IS NOT DISTINCT FROM OLD.cutoff_days
           AND NEW.previous_regular_pay_date IS NOT DISTINCT FROM OLD.previous_regular_pay_date
           AND NEW.lock_mode IS NOT DISTINCT FROM OLD.lock_mode
           AND NEW.cutoff_enforcement_starts_on IS NOT DISTINCT FROM OLD.cutoff_enforcement_starts_on
       AND EXISTS (
         SELECT 1 FROM payroll_batch_supersessions s
         WHERE s.payroll_batch_id = OLD.payroll_batch_id
           AND s.payroll_calendar_period_id = OLD.id
           AND s.publication_id = NEW.publication_id
           AND s.new_cutoff_at = NEW.cutoff_at
       ) THEN
      RETURN NEW;
    END IF;
    RAISE EXCEPTION 'finalized payroll calendar periods are immutable';
  END IF;

  IF (CURRENT_TIMESTAMP AT TIME ZONE 'UTC') >= OLD.cutoff_at
     AND (
       NEW.external_pay_period_id IS DISTINCT FROM OLD.external_pay_period_id
       OR NEW.start_date IS DISTINCT FROM OLD.start_date
       OR NEW.end_date IS DISTINCT FROM OLD.end_date
       OR NEW.pay_date IS DISTINCT FROM OLD.pay_date
       OR NEW.cutoff_at IS DISTINCT FROM OLD.cutoff_at
       OR NEW.time_zone IS DISTINCT FROM OLD.time_zone
       OR NEW.cutoff_days_before IS DISTINCT FROM OLD.cutoff_days_before
       OR NEW.schema_version IS DISTINCT FROM OLD.schema_version
       OR NEW.cutoff_rule IS DISTINCT FROM OLD.cutoff_rule
       OR NEW.cutoff_days IS DISTINCT FROM OLD.cutoff_days
       OR NEW.previous_regular_pay_date IS DISTINCT FROM OLD.previous_regular_pay_date
       OR NEW.schedule_version IS DISTINCT FROM OLD.schedule_version
       OR NEW.publication_id IS DISTINCT FROM OLD.publication_id
       OR NEW.request_checksum IS DISTINCT FROM OLD.request_checksum
       OR NEW.cutoff_source IS DISTINCT FROM OLD.cutoff_source
       OR NEW.policy_cutoff_at IS DISTINCT FROM OLD.policy_cutoff_at
       OR NEW.cutoff_override IS DISTINCT FROM OLD.cutoff_override
     ) THEN
    RAISE EXCEPTION 'payroll calendar schedules cannot change after cutoff';
  END IF;

  RETURN NEW;
END;
$$;


--
-- Name: protect_payroll_calendar_revision(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.protect_payroll_calendar_revision() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
  RAISE EXCEPTION 'payroll calendar revisions are append-only';
END;
$$;


--
-- Name: protect_payroll_integration_command(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.protect_payroll_integration_command() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
  RAISE EXCEPTION 'payroll integration commands are append-only';
END;
$$;


--
-- Name: protect_payroll_lock_rollout(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.protect_payroll_lock_rollout() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
  RAISE EXCEPTION 'installation payroll lock rollout is immutable';
END;
$$;


--
-- Name: protect_payroll_outbox_payload(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.protect_payroll_outbox_payload() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
  IF TG_OP = 'DELETE' THEN
    RAISE EXCEPTION 'payroll outbox events cannot be deleted';
  END IF;

  IF NEW.event_id IS DISTINCT FROM OLD.event_id
     OR NEW.event_type IS DISTINCT FROM OLD.event_type
     OR NEW.payroll_calendar_period_id IS DISTINCT FROM OLD.payroll_calendar_period_id
     OR NEW.payload IS DISTINCT FROM OLD.payload
     OR NEW.occurred_at IS DISTINCT FROM OLD.occurred_at
     OR NEW.created_at IS DISTINCT FROM OLD.created_at THEN
    RAISE EXCEPTION 'payroll outbox event payloads are immutable';
  END IF;

  RETURN NEW;
END;
$$;


--
-- Name: protect_payroll_payment_attestation_history(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.protect_payroll_payment_attestation_history() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
  IF TG_OP = 'DELETE' OR TG_OP = 'TRUNCATE' THEN
    RAISE EXCEPTION 'Payment report history is append-only';
  END IF;
  IF (to_jsonb(NEW) - ARRAY['status', 'retracted_at', 'retracted_by_id', 'retraction_reason', 'resolved_at', 'resolved_by_id', 'resolution_reason', 'resolved_manual_allocation_id', 'resolved_issued_event_id', 'resolution_evidence', 'lock_version', 'updated_at'])
      IS DISTINCT FROM (to_jsonb(OLD) - ARRAY['status', 'retracted_at', 'retracted_by_id', 'retraction_reason', 'resolved_at', 'resolved_by_id', 'resolution_reason', 'resolved_manual_allocation_id', 'resolved_issued_event_id', 'resolution_evidence', 'lock_version', 'updated_at'])
      OR OLD.status <> 'pending_evidence' THEN
    RAISE EXCEPTION 'Payment report history and resolution anchors are immutable';
  END IF;
  RETURN NEW;
END;
$$;


--
-- Name: protect_payroll_period_ownership_fence_events(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.protect_payroll_period_ownership_fence_events() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
  RAISE EXCEPTION 'Period ownership fence events are append-only evidence'
    USING ERRCODE = 'check_violation';
END;
$$;


--
-- Name: protect_payroll_period_ownership_fences(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.protect_payroll_period_ownership_fences() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
  IF TG_OP IN ('DELETE', 'TRUNCATE') THEN
    RAISE EXCEPTION 'Period ownership fences are retained evidence and cannot be deleted'
      USING ERRCODE = 'check_violation';
  END IF;

  IF (NEW.id, NEW.source_key, NEW.created_at) IS DISTINCT FROM (OLD.id, OLD.source_key, OLD.created_at) THEN
    RAISE EXCEPTION 'Period ownership fence identity is immutable'
      USING ERRCODE = 'check_violation';
  END IF;

  IF NEW.activation_generation <= OLD.activation_generation THEN
    RAISE EXCEPTION 'Period ownership fence generation must strictly increase'
      USING ERRCODE = 'check_violation';
  END IF;

  IF NOT (
    (OLD.state = 'fenced' AND NEW.state IN ('fenced', 'legacy_open')) OR
    (OLD.state = 'legacy_open' AND NEW.state = 'fenced')
  ) THEN
    RAISE EXCEPTION 'Period ownership fence cannot move from % to %', OLD.state, NEW.state
      USING ERRCODE = 'check_violation';
  END IF;

  IF OLD.state = 'fenced' AND NEW.native_effective_on IS DISTINCT FROM OLD.native_effective_on THEN
    RAISE EXCEPTION 'The native effective date is immutable while the fence is active'
      USING ERRCODE = 'check_violation';
  END IF;

  IF OLD.state = 'fenced' AND NEW.source_connection_uuid IS DISTINCT FROM OLD.source_connection_uuid THEN
    RAISE EXCEPTION 'The source connection identity is immutable while the fence is active'
      USING ERRCODE = 'check_violation';
  END IF;

  RETURN NEW;
END;
$$;


--
-- Name: refuse_superseded_payroll_batch_receipt(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.refuse_superseded_payroll_batch_receipt() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
  PERFORM 1 FROM payroll_batches WHERE id = NEW.payroll_batch_id FOR SHARE;
  IF EXISTS (SELECT 1 FROM payroll_batch_supersessions s WHERE s.payroll_batch_id = NEW.payroll_batch_id) THEN
    RAISE EXCEPTION 'payroll batch % was superseded by a lock reopen', NEW.payroll_batch_id;
  END IF;
  RETURN NEW;
END;
$$;


--
-- Name: refuse_superseded_settlement_case_origin(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.refuse_superseded_settlement_case_origin() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
  PERFORM 1 FROM payroll_batches WHERE id = NEW.origin_payroll_batch_id FOR SHARE;
  IF EXISTS (SELECT 1 FROM payroll_batch_supersessions s WHERE s.payroll_batch_id = NEW.origin_payroll_batch_id) THEN
    RAISE EXCEPTION 'payroll batch % was superseded by a lock reopen', NEW.origin_payroll_batch_id;
  END IF;
  RETURN NEW;
END;
$$;


--
-- Name: require_audited_manual_calendar_lock(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.require_audited_manual_calendar_lock() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
  IF NEW.lock_mode = 'manual' AND NEW.status = 'finalized' THEN
    IF NOT EXISTS (
      SELECT 1 FROM payroll_batches batch
      JOIN users actor ON actor.id = batch.finalized_by_id
      JOIN audit_logs audit ON audit.auditable_type = 'PayrollBatch'
        AND audit.auditable_id = batch.id
        AND audit.action = 'payroll_batch.finalized'
        AND audit.user_id = actor.id
      WHERE batch.id = NEW.payroll_batch_id
        AND batch.start_date = NEW.start_date AND batch.end_date = NEW.end_date
        AND batch.finalized_at = batch.cutoff_at
        AND audit.metadata->>'manual_calendar_lock' = 'true'
        AND audit.metadata->>'automated_cutoff' = 'false'
        AND length(trim(audit.metadata->>'calendar_lock_reason')) > 0
    ) THEN
      RAISE EXCEPTION 'manual calendar finalization requires an explicit audited manual lock with a persisted actor and reason';
    END IF;
  END IF;
  RETURN NEW;
END;
$$;


--
-- Name: require_payroll_batch_reopen_generation(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.require_payroll_batch_reopen_generation() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
  IF COALESCE(NEW.payload->>'purpose', 'regular') = 'regular' AND NEW.reopen_generation <> (
    SELECT count(*) FROM payroll_batches b
    JOIN payroll_batch_supersessions s ON s.payroll_batch_id = b.id
    WHERE b.start_date = NEW.start_date AND b.end_date = NEW.end_date
      AND COALESCE(b.payload->>'purpose', 'regular') = 'regular'
  ) THEN
    RAISE EXCEPTION 'a regular payroll batch must follow every superseded batch for its dates';
  END IF;
  RETURN NEW;
END;
$$;


SET default_tablespace = '';

SET default_table_access_method = heap;

--
-- Name: active_storage_attachments; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.active_storage_attachments (
    id bigint NOT NULL,
    name character varying NOT NULL,
    record_type character varying NOT NULL,
    record_id bigint NOT NULL,
    blob_id bigint NOT NULL,
    created_at timestamp(6) without time zone NOT NULL
);


--
-- Name: active_storage_attachments_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

CREATE SEQUENCE public.active_storage_attachments_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


--
-- Name: active_storage_attachments_id_seq; Type: SEQUENCE OWNED BY; Schema: public; Owner: -
--

ALTER SEQUENCE public.active_storage_attachments_id_seq OWNED BY public.active_storage_attachments.id;


--
-- Name: active_storage_blobs; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.active_storage_blobs (
    id bigint NOT NULL,
    key character varying NOT NULL,
    filename character varying NOT NULL,
    content_type character varying,
    metadata text,
    service_name character varying NOT NULL,
    byte_size bigint NOT NULL,
    checksum character varying,
    created_at timestamp(6) without time zone NOT NULL
);


--
-- Name: active_storage_blobs_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

CREATE SEQUENCE public.active_storage_blobs_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


--
-- Name: active_storage_blobs_id_seq; Type: SEQUENCE OWNED BY; Schema: public; Owner: -
--

ALTER SEQUENCE public.active_storage_blobs_id_seq OWNED BY public.active_storage_blobs.id;


--
-- Name: active_storage_variant_records; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.active_storage_variant_records (
    id bigint NOT NULL,
    blob_id bigint NOT NULL,
    variation_digest character varying NOT NULL
);


--
-- Name: active_storage_variant_records_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

CREATE SEQUENCE public.active_storage_variant_records_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


--
-- Name: active_storage_variant_records_id_seq; Type: SEQUENCE OWNED BY; Schema: public; Owner: -
--

ALTER SEQUENCE public.active_storage_variant_records_id_seq OWNED BY public.active_storage_variant_records.id;


--
-- Name: ar_internal_metadata; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.ar_internal_metadata (
    key character varying NOT NULL,
    value character varying,
    created_at timestamp(6) without time zone NOT NULL,
    updated_at timestamp(6) without time zone NOT NULL
);


--
-- Name: audit_logs; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.audit_logs (
    id bigint NOT NULL,
    auditable_type character varying NOT NULL,
    auditable_id bigint NOT NULL,
    action character varying NOT NULL,
    user_id bigint,
    changes_made jsonb,
    metadata jsonb DEFAULT '{}'::jsonb NOT NULL,
    created_at timestamp(6) without time zone NOT NULL,
    updated_at timestamp(6) without time zone NOT NULL,
    event_category character varying DEFAULT 'activity'::character varying NOT NULL,
    occurred_at timestamp(6) without time zone NOT NULL,
    actor_name character varying,
    actor_email character varying,
    actor_role character varying,
    actor_kind character varying DEFAULT 'user'::character varying NOT NULL,
    source character varying DEFAULT 'web'::character varying NOT NULL,
    subject_name character varying,
    outcome character varying DEFAULT 'succeeded'::character varying NOT NULL,
    request_id character varying,
    ip_address character varying,
    user_agent character varying,
    correlation_id character varying,
    session_fingerprint character varying
);


--
-- Name: audit_logs_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

CREATE SEQUENCE public.audit_logs_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


--
-- Name: audit_logs_id_seq; Type: SEQUENCE OWNED BY; Schema: public; Owner: -
--

ALTER SEQUENCE public.audit_logs_id_seq OWNED BY public.audit_logs.id;


--
-- Name: employee_pay_rates; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.employee_pay_rates (
    id bigint NOT NULL,
    user_id bigint NOT NULL,
    time_category_id bigint NOT NULL,
    hourly_rate_cents integer NOT NULL,
    created_at timestamp(6) without time zone NOT NULL,
    updated_at timestamp(6) without time zone NOT NULL
);


--
-- Name: employee_pay_rates_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

CREATE SEQUENCE public.employee_pay_rates_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


--
-- Name: employee_pay_rates_id_seq; Type: SEQUENCE OWNED BY; Schema: public; Owner: -
--

ALTER SEQUENCE public.employee_pay_rates_id_seq OWNED BY public.employee_pay_rates.id;


--
-- Name: kiosk_device_sessions; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.kiosk_device_sessions (
    id bigint NOT NULL,
    user_id bigint NOT NULL,
    expires_at timestamp(6) without time zone NOT NULL,
    revoked_at timestamp(6) without time zone,
    created_at timestamp(6) without time zone NOT NULL,
    updated_at timestamp(6) without time zone NOT NULL
);


--
-- Name: kiosk_device_sessions_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

CREATE SEQUENCE public.kiosk_device_sessions_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


--
-- Name: kiosk_device_sessions_id_seq; Type: SEQUENCE OWNED BY; Schema: public; Owner: -
--

ALTER SEQUENCE public.kiosk_device_sessions_id_seq OWNED BY public.kiosk_device_sessions.id;


--
-- Name: leave_requests; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.leave_requests (
    id bigint NOT NULL,
    user_id bigint NOT NULL,
    reviewed_by_id bigint,
    leave_type character varying NOT NULL,
    start_date date NOT NULL,
    end_date date NOT NULL,
    status character varying DEFAULT 'pending'::character varying NOT NULL,
    reason text,
    review_note text,
    reviewed_at timestamp(6) without time zone,
    created_at timestamp(6) without time zone NOT NULL,
    updated_at timestamp(6) without time zone NOT NULL,
    cancelled_by_id bigint,
    cancelled_at timestamp(6) without time zone,
    lock_version integer DEFAULT 0 NOT NULL
);


--
-- Name: leave_requests_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

CREATE SEQUENCE public.leave_requests_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


--
-- Name: leave_requests_id_seq; Type: SEQUENCE OWNED BY; Schema: public; Owner: -
--

ALTER SEQUENCE public.leave_requests_id_seq OWNED BY public.leave_requests.id;


--
-- Name: pay_document_deliveries; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.pay_document_deliveries (
    id bigint NOT NULL,
    user_id bigint NOT NULL,
    sent_by_id bigint NOT NULL,
    pay_document_request_id bigint,
    origin character varying NOT NULL,
    recipient_email character varying NOT NULL,
    recipient_kind character varying NOT NULL,
    token_digest character varying NOT NULL,
    expires_at timestamp(6) without time zone NOT NULL,
    max_downloads_per_document integer NOT NULL,
    revoked_at timestamp(6) without time zone,
    revoked_by_id bigint,
    email_status character varying DEFAULT 'pending'::character varying NOT NULL,
    emailed_at timestamp(6) without time zone,
    created_at timestamp(6) without time zone NOT NULL,
    updated_at timestamp(6) without time zone NOT NULL,
    former_staff_access boolean DEFAULT false NOT NULL,
    CONSTRAINT pay_document_deliveries_download_cap CHECK ((max_downloads_per_document > 0)),
    CONSTRAINT pay_document_deliveries_email_status CHECK (((email_status)::text = ANY (ARRAY[('pending'::character varying)::text, ('sent'::character varying)::text, ('captured'::character varying)::text, ('failed'::character varying)::text]))),
    CONSTRAINT pay_document_deliveries_origin CHECK (((origin)::text = ANY (ARRAY[('sender'::character varying)::text, ('self'::character varying)::text]))),
    CONSTRAINT pay_document_deliveries_recipient_kind CHECK (((recipient_kind)::text = ANY (ARRAY[('on_file'::character varying)::text, ('typed'::character varying)::text])))
);


--
-- Name: pay_document_deliveries_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

CREATE SEQUENCE public.pay_document_deliveries_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


--
-- Name: pay_document_deliveries_id_seq; Type: SEQUENCE OWNED BY; Schema: public; Owner: -
--

ALTER SEQUENCE public.pay_document_deliveries_id_seq OWNED BY public.pay_document_deliveries.id;


--
-- Name: pay_document_downloads; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.pay_document_downloads (
    id bigint NOT NULL,
    pay_document_delivery_id bigint NOT NULL,
    pay_document_item_id bigint NOT NULL,
    bundled boolean DEFAULT false NOT NULL,
    ip_address character varying,
    user_agent character varying(1000),
    created_at timestamp(6) without time zone NOT NULL
);


--
-- Name: pay_document_downloads_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

CREATE SEQUENCE public.pay_document_downloads_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


--
-- Name: pay_document_downloads_id_seq; Type: SEQUENCE OWNED BY; Schema: public; Owner: -
--

ALTER SEQUENCE public.pay_document_downloads_id_seq OWNED BY public.pay_document_downloads.id;


--
-- Name: pay_document_items; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.pay_document_items (
    id bigint NOT NULL,
    pay_document_delivery_id bigint NOT NULL,
    kind character varying NOT NULL,
    reference character varying NOT NULL,
    document_date date,
    period_start date,
    period_end date,
    "position" integer DEFAULT 0 NOT NULL,
    download_count integer DEFAULT 0 NOT NULL,
    created_at timestamp(6) without time zone NOT NULL,
    updated_at timestamp(6) without time zone NOT NULL,
    CONSTRAINT pay_document_items_download_count CHECK ((download_count >= 0)),
    CONSTRAINT pay_document_items_kind CHECK (((kind)::text = 'pay_statement'::text))
);


--
-- Name: pay_document_items_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

CREATE SEQUENCE public.pay_document_items_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


--
-- Name: pay_document_items_id_seq; Type: SEQUENCE OWNED BY; Schema: public; Owner: -
--

ALTER SEQUENCE public.pay_document_items_id_seq OWNED BY public.pay_document_items.id;


--
-- Name: pay_document_requests; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.pay_document_requests (
    id bigint NOT NULL,
    user_id bigint NOT NULL,
    source character varying NOT NULL,
    document_kind character varying DEFAULT 'pay_statement'::character varying NOT NULL,
    scope character varying NOT NULL,
    document_reference character varying,
    document_date date,
    year integer,
    recipient_kind character varying NOT NULL,
    recipient_email character varying,
    status character varying DEFAULT 'open'::character varying NOT NULL,
    resolved_by_id bigint,
    resolved_at timestamp(6) without time zone,
    resolution_note character varying(500),
    created_at timestamp(6) without time zone NOT NULL,
    updated_at timestamp(6) without time zone NOT NULL,
    CONSTRAINT pay_document_requests_kind CHECK (((document_kind)::text = 'pay_statement'::text)),
    CONSTRAINT pay_document_requests_recipient_kind CHECK (((recipient_kind)::text = ANY (ARRAY[('on_file'::character varying)::text, ('typed'::character varying)::text]))),
    CONSTRAINT pay_document_requests_scope CHECK (((scope)::text = ANY (ARRAY[('latest'::character varying)::text, ('pay_date'::character varying)::text, ('year'::character varying)::text]))),
    CONSTRAINT pay_document_requests_source CHECK (((source)::text = ANY (ARRAY[('kiosk'::character varying)::text, ('web'::character varying)::text]))),
    CONSTRAINT pay_document_requests_status CHECK (((status)::text = ANY (ARRAY[('open'::character varying)::text, ('fulfilled'::character varying)::text, ('dismissed'::character varying)::text]))),
    CONSTRAINT pay_document_requests_typed_email CHECK ((((recipient_kind)::text = 'typed'::text) = (recipient_email IS NOT NULL)))
);


--
-- Name: pay_document_requests_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

CREATE SEQUENCE public.pay_document_requests_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


--
-- Name: pay_document_requests_id_seq; Type: SEQUENCE OWNED BY; Schema: public; Owner: -
--

ALTER SEQUENCE public.pay_document_requests_id_seq OWNED BY public.pay_document_requests.id;


--
-- Name: payroll_account_link_sessions; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.payroll_account_link_sessions (
    id bigint NOT NULL,
    token_digest character varying NOT NULL,
    external_system character varying DEFAULT 'cornerstone_payroll'::character varying NOT NULL,
    external_actor_id character varying NOT NULL,
    external_actor_email character varying,
    return_url character varying NOT NULL,
    expires_at timestamp(6) without time zone NOT NULL,
    consumed_at timestamp(6) without time zone,
    linked_user_id bigint,
    created_at timestamp(6) without time zone NOT NULL,
    updated_at timestamp(6) without time zone NOT NULL
);


--
-- Name: payroll_account_link_sessions_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

CREATE SEQUENCE public.payroll_account_link_sessions_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


--
-- Name: payroll_account_link_sessions_id_seq; Type: SEQUENCE OWNED BY; Schema: public; Owner: -
--

ALTER SEQUENCE public.payroll_account_link_sessions_id_seq OWNED BY public.payroll_account_link_sessions.id;


--
-- Name: payroll_account_links; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.payroll_account_links (
    id bigint NOT NULL,
    user_id bigint NOT NULL,
    external_system character varying DEFAULT 'cornerstone_payroll'::character varying NOT NULL,
    external_actor_id character varying NOT NULL,
    external_actor_email character varying,
    active boolean DEFAULT true NOT NULL,
    linked_at timestamp(6) without time zone NOT NULL,
    revoked_at timestamp(6) without time zone,
    created_at timestamp(6) without time zone NOT NULL,
    updated_at timestamp(6) without time zone NOT NULL
);


--
-- Name: payroll_account_links_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

CREATE SEQUENCE public.payroll_account_links_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


--
-- Name: payroll_account_links_id_seq; Type: SEQUENCE OWNED BY; Schema: public; Owner: -
--

ALTER SEQUENCE public.payroll_account_links_id_seq OWNED BY public.payroll_account_links.id;


--
-- Name: payroll_batch_entries; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.payroll_batch_entries (
    id bigint NOT NULL,
    payroll_batch_id bigint NOT NULL,
    source_time_entry_id bigint NOT NULL,
    source_user_id bigint NOT NULL,
    source_category_id bigint,
    work_date date NOT NULL,
    week_start date NOT NULL,
    total_hours numeric(8,2) DEFAULT 0.0 NOT NULL,
    regular_hours numeric(8,2) DEFAULT 0.0 NOT NULL,
    overtime_hours numeric(8,2) DEFAULT 0.0 NOT NULL,
    effective_rate_cents integer,
    source_kind character varying NOT NULL,
    line_key character varying NOT NULL,
    snapshot jsonb DEFAULT '{}'::jsonb NOT NULL,
    created_at timestamp(6) without time zone NOT NULL,
    updated_at timestamp(6) without time zone NOT NULL,
    source_user_uuid uuid
);


--
-- Name: payroll_batch_entries_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

CREATE SEQUENCE public.payroll_batch_entries_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


--
-- Name: payroll_batch_entries_id_seq; Type: SEQUENCE OWNED BY; Schema: public; Owner: -
--

ALTER SEQUENCE public.payroll_batch_entries_id_seq OWNED BY public.payroll_batch_entries.id;


--
-- Name: payroll_batch_exclusions; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.payroll_batch_exclusions (
    id bigint NOT NULL,
    payroll_batch_id bigint NOT NULL,
    source_time_entry_id bigint NOT NULL,
    source_user_id bigint NOT NULL,
    reason character varying NOT NULL,
    held_total_hours numeric(8,2) DEFAULT 0.0 NOT NULL,
    held_regular_hours numeric(8,2) DEFAULT 0.0 NOT NULL,
    held_overtime_hours numeric(8,2) DEFAULT 0.0 NOT NULL,
    first_excluded_batch_public_id character varying,
    snapshot jsonb DEFAULT '{}'::jsonb NOT NULL,
    created_at timestamp(6) without time zone NOT NULL,
    updated_at timestamp(6) without time zone NOT NULL,
    source_user_uuid uuid
);


--
-- Name: payroll_batch_exclusions_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

CREATE SEQUENCE public.payroll_batch_exclusions_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


--
-- Name: payroll_batch_exclusions_id_seq; Type: SEQUENCE OWNED BY; Schema: public; Owner: -
--

ALTER SEQUENCE public.payroll_batch_exclusions_id_seq OWNED BY public.payroll_batch_exclusions.id;


--
-- Name: payroll_batch_processing_events; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.payroll_batch_processing_events (
    id bigint NOT NULL,
    payroll_batch_id bigint NOT NULL,
    event_id character varying NOT NULL,
    status character varying NOT NULL,
    external_system character varying NOT NULL,
    external_pay_period_id character varying,
    occurred_at timestamp(6) without time zone NOT NULL,
    metadata jsonb DEFAULT '{}'::jsonb NOT NULL,
    created_at timestamp(6) without time zone NOT NULL,
    updated_at timestamp(6) without time zone NOT NULL
);


--
-- Name: payroll_batch_processing_events_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

CREATE SEQUENCE public.payroll_batch_processing_events_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


--
-- Name: payroll_batch_processing_events_id_seq; Type: SEQUENCE OWNED BY; Schema: public; Owner: -
--

ALTER SEQUENCE public.payroll_batch_processing_events_id_seq OWNED BY public.payroll_batch_processing_events.id;


--
-- Name: payroll_batch_supersessions; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.payroll_batch_supersessions (
    id bigint NOT NULL,
    payroll_batch_id bigint NOT NULL,
    payroll_calendar_period_id bigint NOT NULL,
    reopen_id uuid NOT NULL,
    publication_id uuid NOT NULL,
    schedule_version integer NOT NULL,
    reason text NOT NULL,
    set_by jsonb NOT NULL,
    previous_cutoff_at timestamp(6) without time zone NOT NULL,
    new_cutoff_at timestamp(6) without time zone NOT NULL,
    superseded_at timestamp(6) without time zone NOT NULL,
    created_at timestamp(6) without time zone NOT NULL,
    CONSTRAINT check_payroll_batch_supersession_actor CHECK (((jsonb_typeof(set_by) = 'object'::text) AND (length(btrim(COALESCE((set_by ->> 'name'::text), ''::text))) > 0))),
    CONSTRAINT check_payroll_batch_supersession_cutoff CHECK ((new_cutoff_at > previous_cutoff_at)),
    CONSTRAINT check_payroll_batch_supersession_reason CHECK (((length(btrim(reason)) > 0) AND (length(reason) <= 500)))
);


--
-- Name: payroll_batch_supersessions_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

CREATE SEQUENCE public.payroll_batch_supersessions_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


--
-- Name: payroll_batch_supersessions_id_seq; Type: SEQUENCE OWNED BY; Schema: public; Owner: -
--

ALTER SEQUENCE public.payroll_batch_supersessions_id_seq OWNED BY public.payroll_batch_supersessions.id;


--
-- Name: payroll_batches; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.payroll_batches (
    id bigint NOT NULL,
    public_id character varying NOT NULL,
    start_date date NOT NULL,
    end_date date NOT NULL,
    cutoff_at timestamp(6) without time zone NOT NULL,
    finalized_at timestamp(6) without time zone NOT NULL,
    finalized_by_id bigint,
    schema_version character varying DEFAULT '2.0'::character varying NOT NULL,
    checksum character varying NOT NULL,
    payload jsonb DEFAULT '{}'::jsonb NOT NULL,
    summary jsonb DEFAULT '{}'::jsonb NOT NULL,
    issues jsonb DEFAULT '{}'::jsonb NOT NULL,
    created_at timestamp(6) without time zone NOT NULL,
    updated_at timestamp(6) without time zone NOT NULL,
    allocation_contract_version character varying,
    reopen_generation integer DEFAULT 0 NOT NULL,
    CONSTRAINT check_payroll_batches_date_order CHECK ((end_date >= start_date))
);


--
-- Name: payroll_batches_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

CREATE SEQUENCE public.payroll_batches_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


--
-- Name: payroll_batches_id_seq; Type: SEQUENCE OWNED BY; Schema: public; Owner: -
--

ALTER SEQUENCE public.payroll_batches_id_seq OWNED BY public.payroll_batches.id;


--
-- Name: payroll_calendar_period_revisions; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.payroll_calendar_period_revisions (
    id bigint NOT NULL,
    payroll_calendar_period_id bigint NOT NULL,
    schedule_version integer NOT NULL,
    publication_id uuid NOT NULL,
    request_checksum character varying NOT NULL,
    payload jsonb DEFAULT '{}'::jsonb NOT NULL,
    published_at timestamp(6) without time zone NOT NULL,
    created_at timestamp(6) without time zone NOT NULL,
    updated_at timestamp(6) without time zone NOT NULL,
    CONSTRAINT check_payroll_calendar_revision_version CHECK ((schedule_version > 0))
);


--
-- Name: payroll_calendar_period_revisions_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

CREATE SEQUENCE public.payroll_calendar_period_revisions_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


--
-- Name: payroll_calendar_period_revisions_id_seq; Type: SEQUENCE OWNED BY; Schema: public; Owner: -
--

ALTER SEQUENCE public.payroll_calendar_period_revisions_id_seq OWNED BY public.payroll_calendar_period_revisions.id;


--
-- Name: payroll_calendar_periods; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.payroll_calendar_periods (
    id bigint NOT NULL,
    external_pay_period_id character varying NOT NULL,
    start_date date NOT NULL,
    end_date date NOT NULL,
    pay_date date NOT NULL,
    cutoff_at timestamp(6) without time zone NOT NULL,
    time_zone character varying DEFAULT 'Pacific/Guam'::character varying NOT NULL,
    cutoff_days_before integer DEFAULT 7 NOT NULL,
    schedule_version integer NOT NULL,
    publication_id uuid NOT NULL,
    request_checksum character varying NOT NULL,
    status character varying DEFAULT 'scheduled'::character varying NOT NULL,
    payroll_batch_id bigint,
    finalized_at timestamp(6) without time zone,
    finalization_attempts integer DEFAULT 0 NOT NULL,
    last_finalization_attempt_at timestamp(6) without time zone,
    next_finalization_attempt_at timestamp(6) without time zone,
    last_finalization_error character varying,
    lock_version integer DEFAULT 0 NOT NULL,
    created_at timestamp(6) without time zone NOT NULL,
    updated_at timestamp(6) without time zone NOT NULL,
    schema_version character varying DEFAULT '1.0'::character varying NOT NULL,
    cutoff_rule character varying DEFAULT 'before_pay_date'::character varying NOT NULL,
    cutoff_days integer DEFAULT 7 NOT NULL,
    previous_regular_pay_date date,
    overtime_policy jsonb DEFAULT '{}'::jsonb NOT NULL,
    lock_mode character varying DEFAULT 'scheduled'::character varying NOT NULL,
    cutoff_enforcement_starts_on date,
    cutoff_source character varying DEFAULT 'policy'::character varying NOT NULL,
    policy_cutoff_at timestamp(6) without time zone,
    cutoff_override jsonb,
    CONSTRAINT check_payroll_calendar_period_cutoff_date CHECK ((((schema_version)::text = ANY (ARRAY[('1.0'::character varying)::text, ('2.0'::character varying)::text])) AND ((cutoff_rule)::text = ANY (ARRAY[('before_pay_date'::character varying)::text, ('after_previous_regular_payday'::character varying)::text])) AND ((cutoff_days >= 0) AND (cutoff_days <= 31)) AND ((((schema_version)::text = '1.0'::text) AND ((cutoff_rule)::text = 'before_pay_date'::text) AND (cutoff_days = 7) AND (previous_regular_pay_date IS NULL) AND ((((COALESCE(policy_cutoff_at, cutoff_at) AT TIME ZONE 'UTC'::text) AT TIME ZONE 'Pacific/Guam'::text))::date = (pay_date - 7))) OR (((schema_version)::text = '2.0'::text) AND ((((cutoff_rule)::text = 'before_pay_date'::text) AND (previous_regular_pay_date IS NULL) AND ((((COALESCE(policy_cutoff_at, cutoff_at) AT TIME ZONE 'UTC'::text) AT TIME ZONE 'Pacific/Guam'::text))::date = (pay_date - cutoff_days))) OR (((cutoff_rule)::text = 'after_previous_regular_payday'::text) AND (previous_regular_pay_date IS NOT NULL) AND (previous_regular_pay_date < pay_date) AND ((previous_regular_pay_date + cutoff_days) < pay_date) AND ((((COALESCE(policy_cutoff_at, cutoff_at) AT TIME ZONE 'UTC'::text) AT TIME ZONE 'Pacific/Guam'::text))::date = (previous_regular_pay_date + cutoff_days)))))))),
    CONSTRAINT check_payroll_calendar_period_cutoff_days CHECK ((cutoff_days_before = 7)),
    CONSTRAINT check_payroll_calendar_period_cutoff_override CHECK (((((cutoff_source)::text = 'policy'::text) AND (policy_cutoff_at IS NULL) AND (cutoff_override IS NULL)) OR (((cutoff_source)::text = 'override'::text) AND (policy_cutoff_at IS NOT NULL) AND (cutoff_override IS NOT NULL) AND (jsonb_typeof(cutoff_override) = 'object'::text) AND (length(btrim(COALESCE((cutoff_override ->> 'reason'::text), ''::text))) > 0) AND ((lock_mode)::text = 'scheduled'::text) AND ((((cutoff_at AT TIME ZONE 'UTC'::text) AT TIME ZONE 'Pacific/Guam'::text))::date > end_date) AND ((((cutoff_at AT TIME ZONE 'UTC'::text) AT TIME ZONE 'Pacific/Guam'::text))::date <= (pay_date - 2))))),
    CONSTRAINT check_payroll_calendar_period_date_order CHECK ((end_date >= start_date)),
    CONSTRAINT check_payroll_calendar_period_pay_date CHECK ((pay_date > end_date)),
    CONSTRAINT check_payroll_calendar_period_semimonthly CHECK ((((EXTRACT(day FROM start_date) = (1)::numeric) AND (EXTRACT(day FROM end_date) = (15)::numeric) AND (date_trunc('month'::text, (start_date)::timestamp without time zone) = date_trunc('month'::text, (end_date)::timestamp without time zone))) OR ((EXTRACT(day FROM start_date) = (16)::numeric) AND (end_date = ((date_trunc('month'::text, (start_date)::timestamp without time zone) + '1 mon -1 days'::interval))::date)))),
    CONSTRAINT check_payroll_calendar_period_status CHECK (((status)::text = ANY (ARRAY[('scheduled'::character varying)::text, ('failed'::character varying)::text, ('finalized'::character varying)::text]))),
    CONSTRAINT check_payroll_calendar_period_time_zone CHECK (((time_zone)::text = 'Pacific/Guam'::text)),
    CONSTRAINT check_payroll_calendar_period_version CHECK ((schedule_version > 0)),
    CONSTRAINT payroll_calendar_lock_mode_valid CHECK ((((lock_mode)::text = ANY (ARRAY[('manual'::character varying)::text, ('scheduled'::character varying)::text])) AND (((cutoff_enforcement_starts_on IS NULL) AND ((lock_mode)::text = 'scheduled'::text)) OR ((cutoff_enforcement_starts_on IS NOT NULL) AND (EXTRACT(day FROM cutoff_enforcement_starts_on) = ANY (ARRAY[(1)::numeric, (16)::numeric])) AND ((lock_mode)::text =
CASE
    WHEN (start_date < cutoff_enforcement_starts_on) THEN 'manual'::text
    ELSE 'scheduled'::text
END))))),
    CONSTRAINT payroll_calendar_overtime_policy_object CHECK ((jsonb_typeof(overtime_policy) = 'object'::text))
);


--
-- Name: payroll_calendar_periods_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

CREATE SEQUENCE public.payroll_calendar_periods_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


--
-- Name: payroll_calendar_periods_id_seq; Type: SEQUENCE OWNED BY; Schema: public; Owner: -
--

ALTER SEQUENCE public.payroll_calendar_periods_id_seq OWNED BY public.payroll_calendar_periods.id;


--
-- Name: payroll_cutoff_acknowledgements; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.payroll_cutoff_acknowledgements (
    id bigint NOT NULL,
    user_id bigint NOT NULL,
    payroll_calendar_period_id bigint NOT NULL,
    publication_id uuid NOT NULL,
    publication_version integer NOT NULL,
    stage character varying NOT NULL,
    created_at timestamp(6) without time zone NOT NULL,
    updated_at timestamp(6) without time zone NOT NULL,
    CONSTRAINT payroll_cutoff_ack_stage CHECK (((stage)::text = ANY (ARRAY[('24h'::character varying)::text, ('4h'::character varying)::text])))
);


--
-- Name: payroll_cutoff_acknowledgements_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

CREATE SEQUENCE public.payroll_cutoff_acknowledgements_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


--
-- Name: payroll_cutoff_acknowledgements_id_seq; Type: SEQUENCE OWNED BY; Schema: public; Owner: -
--

ALTER SEQUENCE public.payroll_cutoff_acknowledgements_id_seq OWNED BY public.payroll_cutoff_acknowledgements.id;


--
-- Name: payroll_entry_processing_events; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.payroll_entry_processing_events (
    id bigint NOT NULL,
    payroll_batch_id bigint NOT NULL,
    event_id character varying NOT NULL,
    source_time_entry_id bigint NOT NULL,
    source_user_uuid uuid,
    status character varying NOT NULL,
    external_system character varying NOT NULL,
    external_pay_period_id character varying,
    external_payroll_item_id character varying,
    payment_method character varying,
    payment_reference character varying,
    occurred_at timestamp(6) without time zone NOT NULL,
    metadata jsonb DEFAULT '{}'::jsonb NOT NULL,
    created_at timestamp(6) without time zone NOT NULL,
    updated_at timestamp(6) without time zone NOT NULL,
    contract_version character varying,
    source_line_key character varying,
    source_kind character varying,
    total_hours numeric(8,2),
    regular_hours numeric(8,2),
    overtime_hours numeric(8,2),
    payroll_obligation_correction_id bigint,
    CONSTRAINT payroll_entry_events_line_contract_shape CHECK ((((contract_version IS NULL) AND (source_line_key IS NULL) AND (source_kind IS NULL) AND (total_hours IS NULL) AND (regular_hours IS NULL) AND (overtime_hours IS NULL)) OR (((contract_version)::text = '2.0'::text) AND (source_line_key IS NOT NULL) AND ((source_kind)::text = ANY (ARRAY[('current'::character varying)::text, ('carryover'::character varying)::text, ('correction'::character varying)::text])) AND (total_hours IS NOT NULL) AND (regular_hours IS NOT NULL) AND (overtime_hours IS NOT NULL) AND (total_hours = (regular_hours + overtime_hours)))))
);


--
-- Name: payroll_entry_processing_events_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

CREATE SEQUENCE public.payroll_entry_processing_events_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


--
-- Name: payroll_entry_processing_events_id_seq; Type: SEQUENCE OWNED BY; Schema: public; Owner: -
--

ALTER SEQUENCE public.payroll_entry_processing_events_id_seq OWNED BY public.payroll_entry_processing_events.id;


--
-- Name: payroll_integration_commands; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.payroll_integration_commands (
    id bigint NOT NULL,
    command_id uuid NOT NULL,
    action character varying NOT NULL,
    actor_id bigint NOT NULL,
    actor_payroll_integration_uuid uuid NOT NULL,
    target_type character varying NOT NULL,
    target_id bigint NOT NULL,
    expected_version integer NOT NULL,
    request_checksum character varying NOT NULL,
    response_status integer NOT NULL,
    result_metadata jsonb DEFAULT '{}'::jsonb NOT NULL,
    created_at timestamp(6) without time zone NOT NULL,
    updated_at timestamp(6) without time zone NOT NULL,
    CONSTRAINT check_payroll_commands_expected_version CHECK ((expected_version >= 0)),
    CONSTRAINT check_payroll_commands_response_status CHECK (((response_status >= 200) AND (response_status <= 299))),
    CONSTRAINT check_payroll_commands_result_metadata_object CHECK ((jsonb_typeof(result_metadata) = 'object'::text))
);


--
-- Name: payroll_integration_commands_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

CREATE SEQUENCE public.payroll_integration_commands_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


--
-- Name: payroll_integration_commands_id_seq; Type: SEQUENCE OWNED BY; Schema: public; Owner: -
--

ALTER SEQUENCE public.payroll_integration_commands_id_seq OWNED BY public.payroll_integration_commands.id;


--
-- Name: payroll_integration_grants; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.payroll_integration_grants (
    id bigint NOT NULL,
    user_id bigint NOT NULL,
    token_digest character varying NOT NULL,
    token_hint character varying NOT NULL,
    capabilities character varying[] DEFAULT '{}'::character varying[] NOT NULL,
    active boolean DEFAULT true NOT NULL,
    expires_at timestamp(6) without time zone,
    created_at timestamp(6) without time zone NOT NULL,
    updated_at timestamp(6) without time zone NOT NULL,
    CONSTRAINT check_payroll_integration_grant_capabilities CHECK ((capabilities <@ ARRAY['time_approval'::character varying, 'payroll_finalization'::character varying, 'time_correction'::character varying, 'settlement_case_management'::character varying]))
);


--
-- Name: payroll_integration_grants_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

CREATE SEQUENCE public.payroll_integration_grants_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


--
-- Name: payroll_integration_grants_id_seq; Type: SEQUENCE OWNED BY; Schema: public; Owner: -
--

ALTER SEQUENCE public.payroll_integration_grants_id_seq OWNED BY public.payroll_integration_grants.id;


--
-- Name: payroll_late_hours_retirements; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.payroll_late_hours_retirements (
    id bigint NOT NULL,
    original_command_id uuid NOT NULL,
    target_external_pay_period_id character varying NOT NULL,
    origin_payroll_calendar_period_id bigint NOT NULL,
    payroll_batch_id bigint,
    actor_id bigint NOT NULL,
    status character varying NOT NULL,
    reason text NOT NULL,
    created_at timestamp(6) without time zone NOT NULL,
    updated_at timestamp(6) without time zone NOT NULL,
    CONSTRAINT check_late_hours_retirement_intent CHECK ((((target_external_pay_period_id)::text ~ '^[1-9][0-9]*$'::text) AND (length(TRIM(BOTH FROM reason)) > 0))),
    CONSTRAINT check_late_hours_retirement_shape CHECK (((((status)::text = 'no_claim'::text) AND (payroll_batch_id IS NULL)) OR (((status)::text = 'canceled'::text) AND (payroll_batch_id IS NOT NULL))))
);


--
-- Name: payroll_late_hours_retirements_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

CREATE SEQUENCE public.payroll_late_hours_retirements_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


--
-- Name: payroll_late_hours_retirements_id_seq; Type: SEQUENCE OWNED BY; Schema: public; Owner: -
--

ALTER SEQUENCE public.payroll_late_hours_retirements_id_seq OWNED BY public.payroll_late_hours_retirements.id;


--
-- Name: payroll_lock_rollouts; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.payroll_lock_rollouts (
    id bigint NOT NULL,
    cutoff_enforcement_starts_on date NOT NULL,
    configured_by character varying NOT NULL,
    reason text NOT NULL,
    created_at timestamp(6) without time zone NOT NULL,
    updated_at timestamp(6) without time zone NOT NULL,
    CONSTRAINT payroll_lock_rollout_singleton CHECK ((id = 1)),
    CONSTRAINT payroll_lock_rollout_valid_configuration CHECK (((EXTRACT(day FROM cutoff_enforcement_starts_on) = ANY (ARRAY[(1)::numeric, (16)::numeric])) AND (length(TRIM(BOTH FROM configured_by)) > 0) AND (length(TRIM(BOTH FROM reason)) >= 10)))
);


--
-- Name: payroll_lock_rollouts_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

CREATE SEQUENCE public.payroll_lock_rollouts_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


--
-- Name: payroll_lock_rollouts_id_seq; Type: SEQUENCE OWNED BY; Schema: public; Owner: -
--

ALTER SEQUENCE public.payroll_lock_rollouts_id_seq OWNED BY public.payroll_lock_rollouts.id;


--
-- Name: payroll_manual_allocation_events; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.payroll_manual_allocation_events (
    id bigint NOT NULL,
    payroll_manual_allocation_id bigint NOT NULL,
    actor_id bigint NOT NULL,
    event_type character varying NOT NULL,
    occurred_at timestamp(6) without time zone NOT NULL,
    payment_method character varying,
    payment_reference character varying,
    reason text NOT NULL,
    created_at timestamp(6) without time zone NOT NULL,
    updated_at timestamp(6) without time zone NOT NULL,
    payment_effective_on date,
    cancellation_evidence_reference character varying,
    CONSTRAINT check_payroll_manual_allocation_events_type CHECK (((event_type)::text = ANY (ARRAY[('committed'::character varying)::text, ('issued'::character varying)::text, ('voided'::character varying)::text, ('payment_cancelled'::character varying)::text])))
);


--
-- Name: payroll_manual_allocation_events_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

CREATE SEQUENCE public.payroll_manual_allocation_events_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


--
-- Name: payroll_manual_allocation_events_id_seq; Type: SEQUENCE OWNED BY; Schema: public; Owner: -
--

ALTER SEQUENCE public.payroll_manual_allocation_events_id_seq OWNED BY public.payroll_manual_allocation_events.id;


--
-- Name: payroll_manual_allocation_revisions; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.payroll_manual_allocation_revisions (
    id bigint NOT NULL,
    payroll_manual_allocation_id bigint NOT NULL,
    source_time_entry_id bigint NOT NULL,
    recorded_at timestamp(6) without time zone NOT NULL,
    snapshot jsonb NOT NULL
);


--
-- Name: payroll_manual_allocation_revisions_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

CREATE SEQUENCE public.payroll_manual_allocation_revisions_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


--
-- Name: payroll_manual_allocation_revisions_id_seq; Type: SEQUENCE OWNED BY; Schema: public; Owner: -
--

ALTER SEQUENCE public.payroll_manual_allocation_revisions_id_seq OWNED BY public.payroll_manual_allocation_revisions.id;


--
-- Name: payroll_manual_allocations; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.payroll_manual_allocations (
    id bigint NOT NULL,
    time_entry_id bigint NOT NULL,
    user_id bigint NOT NULL,
    recorded_by_id bigint NOT NULL,
    source_user_uuid uuid NOT NULL,
    source_time_entry_version integer NOT NULL,
    work_date date NOT NULL,
    pay_date date NOT NULL,
    time_category_id bigint,
    regular_hours numeric(8,2) NOT NULL,
    overtime_hours numeric(8,2) NOT NULL,
    external_pay_period_id character varying NOT NULL,
    external_payroll_item_id character varying NOT NULL,
    payment_method character varying,
    payment_reference character varying,
    status character varying DEFAULT 'committed'::character varying NOT NULL,
    reason text NOT NULL,
    issued_at timestamp(6) without time zone,
    voided_at timestamp(6) without time zone,
    lock_version integer DEFAULT 0 NOT NULL,
    created_at timestamp(6) without time zone NOT NULL,
    updated_at timestamp(6) without time zone NOT NULL,
    payment_effective_on date,
    payment_cancelled_at timestamp(6) without time zone,
    CONSTRAINT manual_allocation_positive_hours CHECK (((regular_hours >= (0)::numeric) AND (overtime_hours >= (0)::numeric) AND ((regular_hours + overtime_hours) > (0)::numeric))),
    CONSTRAINT manual_allocation_status CHECK (((status)::text = ANY (ARRAY[('committed'::character varying)::text, ('issued'::character varying)::text, ('voided'::character varying)::text])))
);


--
-- Name: payroll_manual_allocations_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

CREATE SEQUENCE public.payroll_manual_allocations_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


--
-- Name: payroll_manual_allocations_id_seq; Type: SEQUENCE OWNED BY; Schema: public; Owner: -
--

ALTER SEQUENCE public.payroll_manual_allocations_id_seq OWNED BY public.payroll_manual_allocations.id;


--
-- Name: payroll_obligation_corrections; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.payroll_obligation_corrections (
    id bigint NOT NULL,
    payroll_batch_entry_id bigint NOT NULL,
    predecessor_event_id bigint NOT NULL,
    command_id character varying NOT NULL,
    request_digest character varying NOT NULL,
    external_system character varying NOT NULL,
    successor_pay_period_id character varying NOT NULL,
    successor_payroll_item_id character varying NOT NULL,
    command jsonb NOT NULL,
    created_at timestamp(6) without time zone NOT NULL,
    CONSTRAINT check_obligation_correction_contract CHECK (((jsonb_typeof(command) = 'object'::text) AND ((command ->> 'contract'::text) = 'payroll_obligation_correction_v1'::text))),
    CONSTRAINT check_obligation_correction_digest CHECK (((request_digest)::text ~ '^[0-9a-f]{64}$'::text))
);


--
-- Name: payroll_obligation_corrections_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

CREATE SEQUENCE public.payroll_obligation_corrections_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


--
-- Name: payroll_obligation_corrections_id_seq; Type: SEQUENCE OWNED BY; Schema: public; Owner: -
--

ALTER SEQUENCE public.payroll_obligation_corrections_id_seq OWNED BY public.payroll_obligation_corrections.id;


--
-- Name: payroll_outbox_events; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.payroll_outbox_events (
    id bigint NOT NULL,
    event_id uuid DEFAULT gen_random_uuid() NOT NULL,
    event_type character varying NOT NULL,
    payroll_calendar_period_id bigint NOT NULL,
    payload jsonb DEFAULT '{}'::jsonb NOT NULL,
    occurred_at timestamp(6) without time zone NOT NULL,
    delivery_status character varying DEFAULT 'pending'::character varying NOT NULL,
    delivery_attempts integer DEFAULT 0 NOT NULL,
    last_delivery_attempt_at timestamp(6) without time zone,
    next_delivery_attempt_at timestamp(6) without time zone,
    delivery_enqueued_until timestamp(6) without time zone,
    delivered_at timestamp(6) without time zone,
    last_response_status integer,
    last_error character varying,
    lock_version integer DEFAULT 0 NOT NULL,
    created_at timestamp(6) without time zone NOT NULL,
    updated_at timestamp(6) without time zone NOT NULL,
    CONSTRAINT check_payroll_outbox_delivery_attempts CHECK ((delivery_attempts >= 0)),
    CONSTRAINT check_payroll_outbox_delivery_status CHECK (((delivery_status)::text = ANY ((ARRAY['pending'::character varying, 'failed'::character varying, 'delivered'::character varying, 'superseded'::character varying])::text[])))
);


--
-- Name: payroll_outbox_events_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

CREATE SEQUENCE public.payroll_outbox_events_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


--
-- Name: payroll_outbox_events_id_seq; Type: SEQUENCE OWNED BY; Schema: public; Owner: -
--

ALTER SEQUENCE public.payroll_outbox_events_id_seq OWNED BY public.payroll_outbox_events.id;


--
-- Name: payroll_payment_attestation_events; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.payroll_payment_attestation_events (
    id bigint NOT NULL,
    payroll_payment_attestation_id bigint NOT NULL,
    actor_id bigint NOT NULL,
    event_type character varying NOT NULL,
    occurred_at timestamp(6) without time zone NOT NULL,
    reason text NOT NULL,
    created_at timestamp(6) without time zone NOT NULL,
    updated_at timestamp(6) without time zone NOT NULL,
    CONSTRAINT payment_attestation_event_type CHECK (((event_type)::text = ANY (ARRAY[('attested'::character varying)::text, ('retracted'::character varying)::text, ('resolved'::character varying)::text])))
);


--
-- Name: payroll_payment_attestation_events_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

CREATE SEQUENCE public.payroll_payment_attestation_events_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


--
-- Name: payroll_payment_attestation_events_id_seq; Type: SEQUENCE OWNED BY; Schema: public; Owner: -
--

ALTER SEQUENCE public.payroll_payment_attestation_events_id_seq OWNED BY public.payroll_payment_attestation_events.id;


--
-- Name: payroll_payment_attestations; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.payroll_payment_attestations (
    id bigint NOT NULL,
    time_entry_id bigint NOT NULL,
    user_id bigint NOT NULL,
    recorded_by_id bigint NOT NULL,
    source_user_uuid uuid NOT NULL,
    source_time_entry_version integer NOT NULL,
    work_date date NOT NULL,
    hours numeric(8,2) NOT NULL,
    status character varying DEFAULT 'pending_evidence'::character varying NOT NULL,
    reason text NOT NULL,
    attested_at timestamp(6) without time zone NOT NULL,
    retracted_at timestamp(6) without time zone,
    retracted_by_id bigint,
    retraction_reason text,
    lock_version integer DEFAULT 0 NOT NULL,
    created_at timestamp(6) without time zone NOT NULL,
    updated_at timestamp(6) without time zone NOT NULL,
    resolved_at timestamp(6) without time zone,
    resolved_by_id bigint,
    resolution_reason text,
    resolved_manual_allocation_id bigint,
    resolved_issued_event_id bigint,
    resolution_evidence jsonb DEFAULT '{}'::jsonb NOT NULL,
    CONSTRAINT payment_attestation_retraction_complete CHECK (((((status)::text = 'pending_evidence'::text) AND (retracted_at IS NULL) AND (retracted_by_id IS NULL) AND (retraction_reason IS NULL) AND (resolved_at IS NULL) AND (resolved_by_id IS NULL) AND (resolution_reason IS NULL) AND (resolved_manual_allocation_id IS NULL) AND (resolved_issued_event_id IS NULL) AND (resolution_evidence = '{}'::jsonb)) OR (((status)::text = 'retracted'::text) AND (retracted_at IS NOT NULL) AND (retracted_by_id IS NOT NULL) AND (retraction_reason IS NOT NULL) AND (resolved_at IS NULL) AND (resolved_by_id IS NULL) AND (resolution_reason IS NULL) AND (resolved_manual_allocation_id IS NULL) AND (resolved_issued_event_id IS NULL) AND (resolution_evidence = '{}'::jsonb)) OR (((status)::text = 'resolved'::text) AND (retracted_at IS NULL) AND (retracted_by_id IS NULL) AND (retraction_reason IS NULL) AND (resolved_at IS NOT NULL) AND (resolved_by_id IS NOT NULL) AND (resolution_reason IS NOT NULL) AND (resolved_manual_allocation_id IS NOT NULL) AND (resolved_issued_event_id IS NOT NULL) AND (jsonb_typeof(resolution_evidence) = 'object'::text) AND (COALESCE((resolution_evidence ->> 'expected_weekly_context_fingerprint'::text), ''::text) ~ '^[0-9a-f]{64}$'::text) AND (COALESCE((resolution_evidence ->> 'payroll_payment_event_type'::text), ''::text) = ANY (ARRAY['delivered_check'::text, 'direct_deposit_confirmation'::text])) AND ((length(COALESCE((resolution_evidence ->> 'payroll_payment_event_id'::text), ''::text)) >= 1) AND (length(COALESCE((resolution_evidence ->> 'payroll_payment_event_id'::text), ''::text)) <= 200))))),
    CONSTRAINT payment_attestation_valid_state CHECK (((hours > (0)::numeric) AND ((status)::text = ANY (ARRAY[('pending_evidence'::character varying)::text, ('retracted'::character varying)::text, ('resolved'::character varying)::text]))))
);


--
-- Name: payroll_payment_attestations_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

CREATE SEQUENCE public.payroll_payment_attestations_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


--
-- Name: payroll_payment_attestations_id_seq; Type: SEQUENCE OWNED BY; Schema: public; Owner: -
--

ALTER SEQUENCE public.payroll_payment_attestations_id_seq OWNED BY public.payroll_payment_attestations.id;


--
-- Name: payroll_period_ownership_fence_events; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.payroll_period_ownership_fence_events (
    id bigint NOT NULL,
    fence_id bigint,
    actor_user_id bigint NOT NULL,
    event_type character varying NOT NULL,
    outcome character varying NOT NULL,
    refusal_code character varying,
    from_state character varying NOT NULL,
    to_state character varying NOT NULL,
    source_connection_uuid character varying,
    activation_generation integer NOT NULL,
    native_effective_on date,
    fence_nonce character varying,
    request_id character varying NOT NULL,
    proof_checksum character varying,
    payload jsonb DEFAULT '{}'::jsonb NOT NULL,
    in_flight_inventory jsonb DEFAULT '{}'::jsonb NOT NULL,
    reason text NOT NULL,
    created_at timestamp(6) without time zone NOT NULL,
    CONSTRAINT payroll_pofe_checksum_check CHECK (((proof_checksum IS NULL) OR ((proof_checksum)::text ~ '^[0-9a-f]{64}$'::text))),
    CONSTRAINT payroll_pofe_from_state_check CHECK (((from_state)::text = ANY (ARRAY[('unconfigured'::character varying)::text, ('legacy_open'::character varying)::text, ('fenced'::character varying)::text]))),
    CONSTRAINT payroll_pofe_generation_check CHECK ((activation_generation >= 0)),
    CONSTRAINT payroll_pofe_outcome_check CHECK (((outcome)::text = ANY (ARRAY[('applied'::character varying)::text, ('refused'::character varying)::text]))),
    CONSTRAINT payroll_pofe_reason_check CHECK (((char_length(btrim(reason)) >= 1) AND (char_length(btrim(reason)) <= 500))),
    CONSTRAINT payroll_pofe_refusal_check CHECK (((((outcome)::text = 'refused'::text) AND (refusal_code IS NOT NULL) AND ((refusal_code)::text ~ '^[a-z][a-z0-9_]*$'::text)) OR (((outcome)::text = 'applied'::text) AND (refusal_code IS NULL)))),
    CONSTRAINT payroll_pofe_request_check CHECK (((request_id)::text ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'::text)),
    CONSTRAINT payroll_pofe_to_state_check CHECK (((to_state)::text = ANY (ARRAY[('unconfigured'::character varying)::text, ('legacy_open'::character varying)::text, ('fenced'::character varying)::text]))),
    CONSTRAINT payroll_pofe_type_check CHECK (((event_type)::text = ANY (ARRAY[('activation_applied'::character varying)::text, ('activation_refused'::character varying)::text, ('release_applied'::character varying)::text, ('release_refused'::character varying)::text, ('stale_generation_rejected'::character varying)::text])))
);


--
-- Name: payroll_period_ownership_fence_events_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

CREATE SEQUENCE public.payroll_period_ownership_fence_events_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


--
-- Name: payroll_period_ownership_fence_events_id_seq; Type: SEQUENCE OWNED BY; Schema: public; Owner: -
--

ALTER SEQUENCE public.payroll_period_ownership_fence_events_id_seq OWNED BY public.payroll_period_ownership_fence_events.id;


--
-- Name: payroll_period_ownership_fences; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.payroll_period_ownership_fences (
    id bigint NOT NULL,
    source_key character varying DEFAULT 'aire_services'::character varying NOT NULL,
    source_connection_uuid character varying NOT NULL,
    state character varying DEFAULT 'fenced'::character varying NOT NULL,
    native_effective_on date NOT NULL,
    activation_generation integer NOT NULL,
    fence_nonce character varying NOT NULL,
    fenced_at timestamp(6) without time zone,
    accounted_at timestamp(6) without time zone,
    proof_checksum character varying,
    in_flight_accounting jsonb DEFAULT '{}'::jsonb NOT NULL,
    released_at timestamp(6) without time zone,
    release_checksum character varying,
    updated_by_user_id bigint NOT NULL,
    lock_version integer DEFAULT 0 NOT NULL,
    created_at timestamp(6) without time zone NOT NULL,
    updated_at timestamp(6) without time zone NOT NULL,
    CONSTRAINT payroll_pof_connection_uuid_check CHECK (((source_connection_uuid)::text ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'::text)),
    CONSTRAINT payroll_pof_effective_day_check CHECK ((isfinite(native_effective_on) AND (EXTRACT(day FROM native_effective_on) = ANY (ARRAY[(1)::numeric, (16)::numeric])))),
    CONSTRAINT payroll_pof_fenced_proof_check CHECK ((((state)::text <> 'fenced'::text) OR ((fenced_at IS NOT NULL) AND (accounted_at IS NOT NULL) AND (proof_checksum IS NOT NULL)))),
    CONSTRAINT payroll_pof_generation_check CHECK ((activation_generation >= 1)),
    CONSTRAINT payroll_pof_nonce_check CHECK (((fence_nonce)::text ~ '^[0-9a-f]{32,64}$'::text)),
    CONSTRAINT payroll_pof_proof_checksum_check CHECK (((proof_checksum IS NULL) OR ((proof_checksum)::text ~ '^[0-9a-f]{64}$'::text))),
    CONSTRAINT payroll_pof_release_checksum_check CHECK (((release_checksum IS NULL) OR ((release_checksum)::text ~ '^[0-9a-f]{64}$'::text))),
    CONSTRAINT payroll_pof_released_proof_check CHECK ((((state)::text <> 'legacy_open'::text) OR ((released_at IS NOT NULL) AND (release_checksum IS NOT NULL)))),
    CONSTRAINT payroll_pof_singleton_check CHECK ((id = 1)),
    CONSTRAINT payroll_pof_source_key_check CHECK (((source_key)::text = 'aire_services'::text)),
    CONSTRAINT payroll_pof_state_check CHECK (((state)::text = ANY (ARRAY[('legacy_open'::character varying)::text, ('fenced'::character varying)::text])))
);


--
-- Name: payroll_period_ownership_fences_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

CREATE SEQUENCE public.payroll_period_ownership_fences_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


--
-- Name: payroll_period_ownership_fences_id_seq; Type: SEQUENCE OWNED BY; Schema: public; Owner: -
--

ALTER SEQUENCE public.payroll_period_ownership_fences_id_seq OWNED BY public.payroll_period_ownership_fences.id;


--
-- Name: payroll_settlement_case_events; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.payroll_settlement_case_events (
    id bigint NOT NULL,
    payroll_settlement_case_id bigint NOT NULL,
    event_id uuid NOT NULL,
    actor_id bigint,
    actor_payroll_integration_uuid uuid,
    event_type character varying NOT NULL,
    from_status character varying,
    to_status character varying NOT NULL,
    occurred_at timestamp(6) without time zone NOT NULL,
    metadata jsonb DEFAULT '{}'::jsonb NOT NULL,
    created_at timestamp(6) without time zone NOT NULL,
    updated_at timestamp(6) without time zone NOT NULL,
    CONSTRAINT check_payroll_settlement_case_events_from_status CHECK (((from_status IS NULL) OR ((from_status)::text = ANY (ARRAY[('open'::character varying)::text, ('scheduled'::character varying)::text, ('in_payroll'::character varying)::text, ('settled'::character varying)::text, ('not_payable'::character varying)::text, ('superseded'::character varying)::text])))),
    CONSTRAINT check_payroll_settlement_case_events_metadata CHECK ((jsonb_typeof(metadata) = 'object'::text)),
    CONSTRAINT check_payroll_settlement_case_events_to_status CHECK (((to_status)::text = ANY (ARRAY[('open'::character varying)::text, ('scheduled'::character varying)::text, ('in_payroll'::character varying)::text, ('settled'::character varying)::text, ('not_payable'::character varying)::text, ('superseded'::character varying)::text]))),
    CONSTRAINT check_payroll_settlement_case_events_type CHECK (((event_type)::text = ANY (ARRAY[('opened'::character varying)::text, ('routed'::character varying)::text, ('rerouted'::character varying)::text, ('corrected'::character varying)::text, ('approval_changed'::character varying)::text, ('included'::character varying)::text, ('imported'::character varying)::text, ('committed'::character varying)::text, ('payment_prepared'::character varying)::text, ('payment_issued'::character varying)::text, ('payment_failed'::character varying)::text, ('payment_voided'::character varying)::text, ('payment_returned'::character varying)::text, ('settled'::character varying)::text, ('marked_not_payable'::character varying)::text, ('superseded'::character varying)::text, ('payment_cancelled'::character varying)::text])))
);


--
-- Name: payroll_settlement_case_events_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

CREATE SEQUENCE public.payroll_settlement_case_events_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


--
-- Name: payroll_settlement_case_events_id_seq; Type: SEQUENCE OWNED BY; Schema: public; Owner: -
--

ALTER SEQUENCE public.payroll_settlement_case_events_id_seq OWNED BY public.payroll_settlement_case_events.id;


--
-- Name: payroll_settlement_cases; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.payroll_settlement_cases (
    id bigint NOT NULL,
    public_id uuid DEFAULT gen_random_uuid() NOT NULL,
    source_time_entry_id bigint NOT NULL,
    source_time_entry_version integer DEFAULT 0 NOT NULL,
    source_user_id bigint NOT NULL,
    source_user_uuid uuid,
    origin_payroll_batch_id bigint NOT NULL,
    origin_payroll_batch_exclusion_id bigint,
    supersedes_case_id bigint,
    target_payroll_calendar_period_id bigint,
    included_payroll_batch_id bigint,
    assigned_to_id bigint,
    origin_reason character varying NOT NULL,
    original_work_date date NOT NULL,
    held_total_hours numeric(8,2) DEFAULT 0.0 NOT NULL,
    destination_kind character varying DEFAULT 'unassigned'::character varying NOT NULL,
    target_external_pay_period_id character varying,
    owner_role character varying DEFAULT 'aire_admins'::character varying NOT NULL,
    action_due_on date NOT NULL,
    status character varying DEFAULT 'open'::character varying NOT NULL,
    resolution_note text,
    resolved_at timestamp(6) without time zone,
    lock_version integer DEFAULT 0 NOT NULL,
    source_snapshot jsonb DEFAULT '{}'::jsonb NOT NULL,
    created_at timestamp(6) without time zone NOT NULL,
    updated_at timestamp(6) without time zone NOT NULL,
    CONSTRAINT check_payroll_settlement_cases_destination CHECK (((destination_kind)::text = ANY (ARRAY[('unassigned'::character varying)::text, ('regular'::character varying)::text, ('supplemental'::character varying)::text, ('not_payable'::character varying)::text]))),
    CONSTRAINT check_payroll_settlement_cases_hours CHECK ((held_total_hours >= (0)::numeric)),
    CONSTRAINT check_payroll_settlement_cases_included_shape CHECK ((((status)::text <> ALL (ARRAY[('in_payroll'::character varying)::text, ('settled'::character varying)::text])) OR ((destination_kind)::text = 'supplemental'::text) OR (included_payroll_batch_id IS NOT NULL))),
    CONSTRAINT check_payroll_settlement_cases_owner_role CHECK (((owner_role)::text = 'aire_admins'::text)),
    CONSTRAINT check_payroll_settlement_cases_resolution_shape CHECK ((((status)::text = ANY (ARRAY[('settled'::character varying)::text, ('not_payable'::character varying)::text, ('superseded'::character varying)::text])) = (resolved_at IS NOT NULL))),
    CONSTRAINT check_payroll_settlement_cases_routing_shape CHECK (((((destination_kind)::text = 'regular'::text) AND (target_payroll_calendar_period_id IS NOT NULL) AND (target_external_pay_period_id IS NOT NULL)) OR (((destination_kind)::text = 'supplemental'::text) AND (target_payroll_calendar_period_id IS NULL) AND (target_external_pay_period_id IS NOT NULL)) OR (((destination_kind)::text = 'unassigned'::text) AND (target_payroll_calendar_period_id IS NULL) AND (target_external_pay_period_id IS NULL) AND ((status)::text = ANY (ARRAY[('open'::character varying)::text, ('superseded'::character varying)::text]))) OR (((destination_kind)::text = 'not_payable'::text) AND (target_payroll_calendar_period_id IS NULL) AND (target_external_pay_period_id IS NULL) AND ((status)::text = 'not_payable'::text)))),
    CONSTRAINT check_payroll_settlement_cases_snapshot CHECK ((jsonb_typeof(source_snapshot) = 'object'::text)),
    CONSTRAINT check_payroll_settlement_cases_status CHECK (((status)::text = ANY (ARRAY[('open'::character varying)::text, ('scheduled'::character varying)::text, ('in_payroll'::character varying)::text, ('settled'::character varying)::text, ('not_payable'::character varying)::text, ('superseded'::character varying)::text])))
);


--
-- Name: payroll_settlement_cases_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

CREATE SEQUENCE public.payroll_settlement_cases_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


--
-- Name: payroll_settlement_cases_id_seq; Type: SEQUENCE OWNED BY; Schema: public; Owner: -
--

ALTER SEQUENCE public.payroll_settlement_cases_id_seq OWNED BY public.payroll_settlement_cases.id;


--
-- Name: payroll_settlement_reconciliations; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.payroll_settlement_reconciliations (
    id bigint NOT NULL,
    payroll_calendar_period_id bigint NOT NULL,
    reconciled_at timestamp(6) without time zone NOT NULL,
    created_at timestamp(6) without time zone NOT NULL,
    updated_at timestamp(6) without time zone NOT NULL
);


--
-- Name: payroll_settlement_reconciliations_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

CREATE SEQUENCE public.payroll_settlement_reconciliations_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


--
-- Name: payroll_settlement_reconciliations_id_seq; Type: SEQUENCE OWNED BY; Schema: public; Owner: -
--

ALTER SEQUENCE public.payroll_settlement_reconciliations_id_seq OWNED BY public.payroll_settlement_reconciliations.id;


--
-- Name: payroll_time_entry_revisions; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.payroll_time_entry_revisions (
    id bigint NOT NULL,
    source_time_entry_id bigint NOT NULL,
    source_version integer NOT NULL,
    source_user_id bigint NOT NULL,
    source_work_date date NOT NULL,
    deleted boolean DEFAULT false NOT NULL,
    recorded_at timestamp(6) without time zone NOT NULL,
    snapshot jsonb DEFAULT '{}'::jsonb NOT NULL,
    CONSTRAINT check_payroll_time_entry_revisions_snapshot CHECK ((jsonb_typeof(snapshot) = 'object'::text))
);


--
-- Name: payroll_time_entry_revisions_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

CREATE SEQUENCE public.payroll_time_entry_revisions_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


--
-- Name: payroll_time_entry_revisions_id_seq; Type: SEQUENCE OWNED BY; Schema: public; Owner: -
--

ALTER SEQUENCE public.payroll_time_entry_revisions_id_seq OWNED BY public.payroll_time_entry_revisions.id;


--
-- Name: report_exports; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.report_exports (
    id bigint NOT NULL,
    public_id character varying NOT NULL,
    export_type character varying NOT NULL,
    readiness_status character varying NOT NULL,
    state character varying DEFAULT 'active'::character varying NOT NULL,
    start_date date NOT NULL,
    end_date date NOT NULL,
    generated_by_id bigint,
    employee_ids jsonb DEFAULT '[]'::jsonb NOT NULL,
    entry_ids jsonb DEFAULT '[]'::jsonb NOT NULL,
    filters jsonb DEFAULT '{}'::jsonb NOT NULL,
    summary jsonb DEFAULT '{}'::jsonb NOT NULL,
    issues jsonb DEFAULT '{}'::jsonb NOT NULL,
    entry_snapshot jsonb DEFAULT '[]'::jsonb NOT NULL,
    checksum character varying NOT NULL,
    protects_entries boolean DEFAULT false NOT NULL,
    generated_at timestamp(6) without time zone NOT NULL,
    stale_at timestamp(6) without time zone,
    stale_reason text,
    download_count integer DEFAULT 1 NOT NULL,
    last_downloaded_at timestamp(6) without time zone NOT NULL,
    created_at timestamp(6) without time zone NOT NULL,
    updated_at timestamp(6) without time zone NOT NULL
);


--
-- Name: report_exports_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

CREATE SEQUENCE public.report_exports_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


--
-- Name: report_exports_id_seq; Type: SEQUENCE OWNED BY; Schema: public; Owner: -
--

ALTER SEQUENCE public.report_exports_id_seq OWNED BY public.report_exports.id;


--
-- Name: review_batch_items; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.review_batch_items (
    id bigint NOT NULL,
    review_batch_id bigint NOT NULL,
    time_entry_id bigint NOT NULL,
    version_before integer NOT NULL,
    version_after integer NOT NULL,
    approved_time boolean DEFAULT false NOT NULL,
    approved_overtime boolean DEFAULT false NOT NULL,
    hours numeric(10,2) DEFAULT 0.0 NOT NULL,
    overtime_hours numeric(10,2) DEFAULT 0.0 NOT NULL,
    before_state jsonb DEFAULT '{}'::jsonb NOT NULL,
    after_state jsonb DEFAULT '{}'::jsonb NOT NULL,
    undone_at timestamp(6) without time zone,
    undone_by_id bigint,
    created_at timestamp(6) without time zone NOT NULL,
    updated_at timestamp(6) without time zone NOT NULL
);


--
-- Name: review_batch_items_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

CREATE SEQUENCE public.review_batch_items_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


--
-- Name: review_batch_items_id_seq; Type: SEQUENCE OWNED BY; Schema: public; Owner: -
--

ALTER SEQUENCE public.review_batch_items_id_seq OWNED BY public.review_batch_items.id;


--
-- Name: review_batches; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.review_batches (
    id bigint NOT NULL,
    public_id character varying NOT NULL,
    actor_id bigint NOT NULL,
    idempotency_key character varying NOT NULL,
    request_fingerprint character varying NOT NULL,
    entry_count integer NOT NULL,
    overtime_count integer DEFAULT 0 NOT NULL,
    hours numeric(10,2) DEFAULT 0.0 NOT NULL,
    undone_at timestamp(6) without time zone,
    undone_by_id bigint,
    created_at timestamp(6) without time zone NOT NULL,
    updated_at timestamp(6) without time zone NOT NULL
);


--
-- Name: review_batches_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

CREATE SEQUENCE public.review_batches_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


--
-- Name: review_batches_id_seq; Type: SEQUENCE OWNED BY; Schema: public; Owner: -
--

ALTER SEQUENCE public.review_batches_id_seq OWNED BY public.review_batches.id;


--
-- Name: schedule_time_presets; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.schedule_time_presets (
    id bigint NOT NULL,
    label character varying NOT NULL,
    start_time time without time zone NOT NULL,
    end_time time without time zone NOT NULL,
    "position" integer DEFAULT 0 NOT NULL,
    active boolean DEFAULT true NOT NULL,
    created_at timestamp(6) without time zone NOT NULL,
    updated_at timestamp(6) without time zone NOT NULL
);


--
-- Name: schedule_time_presets_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

CREATE SEQUENCE public.schedule_time_presets_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


--
-- Name: schedule_time_presets_id_seq; Type: SEQUENCE OWNED BY; Schema: public; Owner: -
--

ALTER SEQUENCE public.schedule_time_presets_id_seq OWNED BY public.schedule_time_presets.id;


--
-- Name: schedules; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.schedules (
    id bigint NOT NULL,
    user_id bigint,
    work_date date NOT NULL,
    start_time time without time zone NOT NULL,
    end_time time without time zone NOT NULL,
    notes text,
    created_by_id bigint,
    created_at timestamp(6) without time zone NOT NULL,
    updated_at timestamp(6) without time zone NOT NULL
);


--
-- Name: schedules_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

CREATE SEQUENCE public.schedules_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


--
-- Name: schedules_id_seq; Type: SEQUENCE OWNED BY; Schema: public; Owner: -
--

ALTER SEQUENCE public.schedules_id_seq OWNED BY public.schedules.id;


--
-- Name: schema_migrations; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.schema_migrations (
    version character varying NOT NULL
);


--
-- Name: settings; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.settings (
    id bigint NOT NULL,
    key character varying,
    value text,
    description character varying,
    created_at timestamp(6) without time zone NOT NULL,
    updated_at timestamp(6) without time zone NOT NULL
);


--
-- Name: settings_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

CREATE SEQUENCE public.settings_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


--
-- Name: settings_id_seq; Type: SEQUENCE OWNED BY; Schema: public; Owner: -
--

ALTER SEQUENCE public.settings_id_seq OWNED BY public.settings.id;


--
-- Name: site_media; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.site_media (
    id bigint NOT NULL,
    title character varying NOT NULL,
    alt_text character varying,
    caption character varying,
    placement character varying NOT NULL,
    media_type character varying DEFAULT 'image'::character varying NOT NULL,
    external_url character varying,
    sort_order integer DEFAULT 0 NOT NULL,
    active boolean DEFAULT true NOT NULL,
    featured boolean DEFAULT false NOT NULL,
    uploaded_by_id bigint,
    metadata jsonb DEFAULT '{}'::jsonb NOT NULL,
    created_at timestamp(6) without time zone NOT NULL,
    updated_at timestamp(6) without time zone NOT NULL
);


--
-- Name: site_media_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

CREATE SEQUENCE public.site_media_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


--
-- Name: site_media_id_seq; Type: SEQUENCE OWNED BY; Schema: public; Owner: -
--

ALTER SEQUENCE public.site_media_id_seq OWNED BY public.site_media.id;


--
-- Name: solid_queue_blocked_executions; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.solid_queue_blocked_executions (
    id bigint NOT NULL,
    job_id bigint NOT NULL,
    queue_name character varying NOT NULL,
    priority integer DEFAULT 0 NOT NULL,
    concurrency_key character varying NOT NULL,
    expires_at timestamp(6) without time zone NOT NULL,
    created_at timestamp(6) without time zone NOT NULL
);


--
-- Name: solid_queue_blocked_executions_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

CREATE SEQUENCE public.solid_queue_blocked_executions_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


--
-- Name: solid_queue_blocked_executions_id_seq; Type: SEQUENCE OWNED BY; Schema: public; Owner: -
--

ALTER SEQUENCE public.solid_queue_blocked_executions_id_seq OWNED BY public.solid_queue_blocked_executions.id;


--
-- Name: solid_queue_claimed_executions; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.solid_queue_claimed_executions (
    id bigint NOT NULL,
    job_id bigint NOT NULL,
    process_id bigint,
    created_at timestamp(6) without time zone NOT NULL
);


--
-- Name: solid_queue_claimed_executions_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

CREATE SEQUENCE public.solid_queue_claimed_executions_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


--
-- Name: solid_queue_claimed_executions_id_seq; Type: SEQUENCE OWNED BY; Schema: public; Owner: -
--

ALTER SEQUENCE public.solid_queue_claimed_executions_id_seq OWNED BY public.solid_queue_claimed_executions.id;


--
-- Name: solid_queue_failed_executions; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.solid_queue_failed_executions (
    id bigint NOT NULL,
    job_id bigint NOT NULL,
    error text,
    created_at timestamp(6) without time zone NOT NULL
);


--
-- Name: solid_queue_failed_executions_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

CREATE SEQUENCE public.solid_queue_failed_executions_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


--
-- Name: solid_queue_failed_executions_id_seq; Type: SEQUENCE OWNED BY; Schema: public; Owner: -
--

ALTER SEQUENCE public.solid_queue_failed_executions_id_seq OWNED BY public.solid_queue_failed_executions.id;


--
-- Name: solid_queue_jobs; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.solid_queue_jobs (
    id bigint NOT NULL,
    queue_name character varying NOT NULL,
    class_name character varying NOT NULL,
    arguments text,
    priority integer DEFAULT 0 NOT NULL,
    active_job_id character varying,
    scheduled_at timestamp(6) without time zone,
    finished_at timestamp(6) without time zone,
    concurrency_key character varying,
    created_at timestamp(6) without time zone NOT NULL,
    updated_at timestamp(6) without time zone NOT NULL
);


--
-- Name: solid_queue_jobs_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

CREATE SEQUENCE public.solid_queue_jobs_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


--
-- Name: solid_queue_jobs_id_seq; Type: SEQUENCE OWNED BY; Schema: public; Owner: -
--

ALTER SEQUENCE public.solid_queue_jobs_id_seq OWNED BY public.solid_queue_jobs.id;


--
-- Name: solid_queue_pauses; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.solid_queue_pauses (
    id bigint NOT NULL,
    queue_name character varying NOT NULL,
    created_at timestamp(6) without time zone NOT NULL
);


--
-- Name: solid_queue_pauses_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

CREATE SEQUENCE public.solid_queue_pauses_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


--
-- Name: solid_queue_pauses_id_seq; Type: SEQUENCE OWNED BY; Schema: public; Owner: -
--

ALTER SEQUENCE public.solid_queue_pauses_id_seq OWNED BY public.solid_queue_pauses.id;


--
-- Name: solid_queue_processes; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.solid_queue_processes (
    id bigint NOT NULL,
    kind character varying NOT NULL,
    last_heartbeat_at timestamp(6) without time zone NOT NULL,
    supervisor_id bigint,
    pid integer NOT NULL,
    hostname character varying,
    metadata text,
    created_at timestamp(6) without time zone NOT NULL,
    name character varying NOT NULL
);


--
-- Name: solid_queue_processes_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

CREATE SEQUENCE public.solid_queue_processes_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


--
-- Name: solid_queue_processes_id_seq; Type: SEQUENCE OWNED BY; Schema: public; Owner: -
--

ALTER SEQUENCE public.solid_queue_processes_id_seq OWNED BY public.solid_queue_processes.id;


--
-- Name: solid_queue_ready_executions; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.solid_queue_ready_executions (
    id bigint NOT NULL,
    job_id bigint NOT NULL,
    queue_name character varying NOT NULL,
    priority integer DEFAULT 0 NOT NULL,
    created_at timestamp(6) without time zone NOT NULL
);


--
-- Name: solid_queue_ready_executions_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

CREATE SEQUENCE public.solid_queue_ready_executions_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


--
-- Name: solid_queue_ready_executions_id_seq; Type: SEQUENCE OWNED BY; Schema: public; Owner: -
--

ALTER SEQUENCE public.solid_queue_ready_executions_id_seq OWNED BY public.solid_queue_ready_executions.id;


--
-- Name: solid_queue_recurring_executions; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.solid_queue_recurring_executions (
    id bigint NOT NULL,
    job_id bigint NOT NULL,
    task_key character varying NOT NULL,
    run_at timestamp(6) without time zone NOT NULL,
    created_at timestamp(6) without time zone NOT NULL
);


--
-- Name: solid_queue_recurring_executions_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

CREATE SEQUENCE public.solid_queue_recurring_executions_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


--
-- Name: solid_queue_recurring_executions_id_seq; Type: SEQUENCE OWNED BY; Schema: public; Owner: -
--

ALTER SEQUENCE public.solid_queue_recurring_executions_id_seq OWNED BY public.solid_queue_recurring_executions.id;


--
-- Name: solid_queue_recurring_tasks; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.solid_queue_recurring_tasks (
    id bigint NOT NULL,
    key character varying NOT NULL,
    schedule character varying NOT NULL,
    command character varying(2048),
    class_name character varying,
    arguments text,
    queue_name character varying,
    priority integer DEFAULT 0,
    static boolean DEFAULT true NOT NULL,
    description text,
    created_at timestamp(6) without time zone NOT NULL,
    updated_at timestamp(6) without time zone NOT NULL
);


--
-- Name: solid_queue_recurring_tasks_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

CREATE SEQUENCE public.solid_queue_recurring_tasks_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


--
-- Name: solid_queue_recurring_tasks_id_seq; Type: SEQUENCE OWNED BY; Schema: public; Owner: -
--

ALTER SEQUENCE public.solid_queue_recurring_tasks_id_seq OWNED BY public.solid_queue_recurring_tasks.id;


--
-- Name: solid_queue_scheduled_executions; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.solid_queue_scheduled_executions (
    id bigint NOT NULL,
    job_id bigint NOT NULL,
    queue_name character varying NOT NULL,
    priority integer DEFAULT 0 NOT NULL,
    scheduled_at timestamp(6) without time zone NOT NULL,
    created_at timestamp(6) without time zone NOT NULL
);


--
-- Name: solid_queue_scheduled_executions_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

CREATE SEQUENCE public.solid_queue_scheduled_executions_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


--
-- Name: solid_queue_scheduled_executions_id_seq; Type: SEQUENCE OWNED BY; Schema: public; Owner: -
--

ALTER SEQUENCE public.solid_queue_scheduled_executions_id_seq OWNED BY public.solid_queue_scheduled_executions.id;


--
-- Name: solid_queue_semaphores; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.solid_queue_semaphores (
    id bigint NOT NULL,
    key character varying NOT NULL,
    value integer DEFAULT 1 NOT NULL,
    expires_at timestamp(6) without time zone NOT NULL,
    created_at timestamp(6) without time zone NOT NULL,
    updated_at timestamp(6) without time zone NOT NULL
);


--
-- Name: solid_queue_semaphores_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

CREATE SEQUENCE public.solid_queue_semaphores_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


--
-- Name: solid_queue_semaphores_id_seq; Type: SEQUENCE OWNED BY; Schema: public; Owner: -
--

ALTER SEQUENCE public.solid_queue_semaphores_id_seq OWNED BY public.solid_queue_semaphores.id;


--
-- Name: time_categories; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.time_categories (
    id bigint NOT NULL,
    name character varying NOT NULL,
    description text,
    is_active boolean DEFAULT true,
    created_at timestamp(6) without time zone NOT NULL,
    updated_at timestamp(6) without time zone NOT NULL,
    key character varying,
    hourly_rate_cents integer
);


--
-- Name: time_categories_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

CREATE SEQUENCE public.time_categories_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


--
-- Name: time_categories_id_seq; Type: SEQUENCE OWNED BY; Schema: public; Owner: -
--

ALTER SEQUENCE public.time_categories_id_seq OWNED BY public.time_categories.id;


--
-- Name: time_entries; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.time_entries (
    id bigint NOT NULL,
    user_id bigint NOT NULL,
    time_category_id bigint,
    work_date date NOT NULL,
    hours numeric(4,2) NOT NULL,
    description text,
    created_at timestamp(6) without time zone NOT NULL,
    updated_at timestamp(6) without time zone NOT NULL,
    break_minutes integer,
    start_time time without time zone,
    end_time time without time zone,
    schedule_id bigint,
    clock_in_at timestamp(6) without time zone,
    clock_out_at timestamp(6) without time zone,
    entry_method character varying DEFAULT 'manual'::character varying NOT NULL,
    status character varying DEFAULT 'completed'::character varying NOT NULL,
    admin_override boolean DEFAULT false NOT NULL,
    attendance_status character varying,
    approval_status character varying,
    approved_by_id bigint,
    approved_at timestamp(6) without time zone,
    approval_note text,
    overtime_status character varying,
    overtime_approved_by_id bigint,
    overtime_approved_at timestamp(6) without time zone,
    overtime_note text,
    clock_source character varying,
    effective_rate_cents_snapshot integer,
    lock_version integer DEFAULT 0 NOT NULL,
    overtime_allocation_signature jsonb,
    allocation_contract_version character varying,
    original_employee_change jsonb,
    rejected_employee_change jsonb,
    employee_corrected_clock_out boolean DEFAULT false NOT NULL
);


--
-- Name: time_entries_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

CREATE SEQUENCE public.time_entries_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


--
-- Name: time_entries_id_seq; Type: SEQUENCE OWNED BY; Schema: public; Owner: -
--

ALTER SEQUENCE public.time_entries_id_seq OWNED BY public.time_entries.id;


--
-- Name: time_entry_breaks; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.time_entry_breaks (
    id bigint NOT NULL,
    time_entry_id bigint NOT NULL,
    start_time timestamp(6) without time zone NOT NULL,
    end_time timestamp(6) without time zone,
    duration_minutes integer,
    created_at timestamp(6) without time zone NOT NULL,
    updated_at timestamp(6) without time zone NOT NULL
);


--
-- Name: time_entry_breaks_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

CREATE SEQUENCE public.time_entry_breaks_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


--
-- Name: time_entry_breaks_id_seq; Type: SEQUENCE OWNED BY; Schema: public; Owner: -
--

ALTER SEQUENCE public.time_entry_breaks_id_seq OWNED BY public.time_entry_breaks.id;


--
-- Name: user_approval_groups; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.user_approval_groups (
    id bigint NOT NULL,
    user_id bigint NOT NULL,
    approval_group character varying NOT NULL,
    created_at timestamp(6) without time zone NOT NULL,
    updated_at timestamp(6) without time zone NOT NULL
);


--
-- Name: user_approval_groups_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

CREATE SEQUENCE public.user_approval_groups_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


--
-- Name: user_approval_groups_id_seq; Type: SEQUENCE OWNED BY; Schema: public; Owner: -
--

ALTER SEQUENCE public.user_approval_groups_id_seq OWNED BY public.user_approval_groups.id;


--
-- Name: user_time_categories; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.user_time_categories (
    id bigint NOT NULL,
    user_id bigint NOT NULL,
    time_category_id bigint NOT NULL,
    hourly_rate_cents integer,
    created_at timestamp(6) without time zone NOT NULL,
    updated_at timestamp(6) without time zone NOT NULL
);


--
-- Name: user_time_categories_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

CREATE SEQUENCE public.user_time_categories_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


--
-- Name: user_time_categories_id_seq; Type: SEQUENCE OWNED BY; Schema: public; Owner: -
--

ALTER SEQUENCE public.user_time_categories_id_seq OWNED BY public.user_time_categories.id;


--
-- Name: users; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.users (
    id bigint NOT NULL,
    clerk_id character varying NOT NULL,
    email character varying,
    first_name character varying,
    last_name character varying,
    role character varying DEFAULT 'employee'::character varying,
    phone character varying,
    created_at timestamp(6) without time zone NOT NULL,
    updated_at timestamp(6) without time zone NOT NULL,
    kiosk_pin_digest character varying,
    kiosk_pin_lookup_hash character varying,
    kiosk_pin_last_rotated_at timestamp(6) without time zone,
    kiosk_enabled boolean DEFAULT false NOT NULL,
    kiosk_failed_attempts_count integer DEFAULT 0 NOT NULL,
    kiosk_locked_until timestamp(6) without time zone,
    approval_group character varying,
    is_active boolean DEFAULT true NOT NULL,
    public_team_enabled boolean DEFAULT false NOT NULL,
    public_team_name character varying,
    public_team_title character varying,
    public_team_sort_order integer DEFAULT 0 NOT NULL,
    staff_title character varying,
    is_intern boolean DEFAULT false NOT NULL,
    public_team_photo_position_x integer DEFAULT 50 NOT NULL,
    public_team_photo_position_y integer DEFAULT 50 NOT NULL,
    personal_access_enabled boolean DEFAULT false NOT NULL,
    profile_source character varying DEFAULT 'local'::character varying NOT NULL,
    time_tracking_enabled boolean DEFAULT false NOT NULL,
    payroll_integration_uuid uuid DEFAULT gen_random_uuid() NOT NULL,
    terminated_at timestamp(6) without time zone,
    termination_effective_on date,
    termination_reason text,
    terminated_by_id bigint,
    my_pay_enabled boolean DEFAULT false NOT NULL,
    admin_edit_version integer DEFAULT 0 NOT NULL,
    public_team_bio text,
    termination_access_snapshot jsonb DEFAULT '{}'::jsonb NOT NULL,
    CONSTRAINT check_public_team_photo_position_x_range CHECK (((public_team_photo_position_x >= 0) AND (public_team_photo_position_x <= 100))),
    CONSTRAINT check_public_team_photo_position_y_range CHECK (((public_team_photo_position_y >= 0) AND (public_team_photo_position_y <= 100))),
    CONSTRAINT check_users_kiosk_matches_time_tracking CHECK ((kiosk_enabled = time_tracking_enabled)),
    CONSTRAINT check_users_profile_source CHECK (((profile_source)::text = ANY (ARRAY[('clerk'::character varying)::text, ('local'::character varying)::text]))),
    CONSTRAINT check_valid_role CHECK (((role)::text = ANY (ARRAY[('owner'::character varying)::text, ('admin'::character varying)::text, ('manager'::character varying)::text, ('employee'::character varying)::text])))
);


--
-- Name: users_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

CREATE SEQUENCE public.users_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


--
-- Name: users_id_seq; Type: SEQUENCE OWNED BY; Schema: public; Owner: -
--

ALTER SEQUENCE public.users_id_seq OWNED BY public.users.id;


--
-- Name: active_storage_attachments id; Type: DEFAULT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.active_storage_attachments ALTER COLUMN id SET DEFAULT nextval('public.active_storage_attachments_id_seq'::regclass);


--
-- Name: active_storage_blobs id; Type: DEFAULT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.active_storage_blobs ALTER COLUMN id SET DEFAULT nextval('public.active_storage_blobs_id_seq'::regclass);


--
-- Name: active_storage_variant_records id; Type: DEFAULT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.active_storage_variant_records ALTER COLUMN id SET DEFAULT nextval('public.active_storage_variant_records_id_seq'::regclass);


--
-- Name: audit_logs id; Type: DEFAULT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.audit_logs ALTER COLUMN id SET DEFAULT nextval('public.audit_logs_id_seq'::regclass);


--
-- Name: employee_pay_rates id; Type: DEFAULT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.employee_pay_rates ALTER COLUMN id SET DEFAULT nextval('public.employee_pay_rates_id_seq'::regclass);


--
-- Name: kiosk_device_sessions id; Type: DEFAULT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.kiosk_device_sessions ALTER COLUMN id SET DEFAULT nextval('public.kiosk_device_sessions_id_seq'::regclass);


--
-- Name: leave_requests id; Type: DEFAULT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.leave_requests ALTER COLUMN id SET DEFAULT nextval('public.leave_requests_id_seq'::regclass);


--
-- Name: pay_document_deliveries id; Type: DEFAULT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.pay_document_deliveries ALTER COLUMN id SET DEFAULT nextval('public.pay_document_deliveries_id_seq'::regclass);


--
-- Name: pay_document_downloads id; Type: DEFAULT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.pay_document_downloads ALTER COLUMN id SET DEFAULT nextval('public.pay_document_downloads_id_seq'::regclass);


--
-- Name: pay_document_items id; Type: DEFAULT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.pay_document_items ALTER COLUMN id SET DEFAULT nextval('public.pay_document_items_id_seq'::regclass);


--
-- Name: pay_document_requests id; Type: DEFAULT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.pay_document_requests ALTER COLUMN id SET DEFAULT nextval('public.pay_document_requests_id_seq'::regclass);


--
-- Name: payroll_account_link_sessions id; Type: DEFAULT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_account_link_sessions ALTER COLUMN id SET DEFAULT nextval('public.payroll_account_link_sessions_id_seq'::regclass);


--
-- Name: payroll_account_links id; Type: DEFAULT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_account_links ALTER COLUMN id SET DEFAULT nextval('public.payroll_account_links_id_seq'::regclass);


--
-- Name: payroll_batch_entries id; Type: DEFAULT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_batch_entries ALTER COLUMN id SET DEFAULT nextval('public.payroll_batch_entries_id_seq'::regclass);


--
-- Name: payroll_batch_exclusions id; Type: DEFAULT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_batch_exclusions ALTER COLUMN id SET DEFAULT nextval('public.payroll_batch_exclusions_id_seq'::regclass);


--
-- Name: payroll_batch_processing_events id; Type: DEFAULT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_batch_processing_events ALTER COLUMN id SET DEFAULT nextval('public.payroll_batch_processing_events_id_seq'::regclass);


--
-- Name: payroll_batch_supersessions id; Type: DEFAULT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_batch_supersessions ALTER COLUMN id SET DEFAULT nextval('public.payroll_batch_supersessions_id_seq'::regclass);


--
-- Name: payroll_batches id; Type: DEFAULT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_batches ALTER COLUMN id SET DEFAULT nextval('public.payroll_batches_id_seq'::regclass);


--
-- Name: payroll_calendar_period_revisions id; Type: DEFAULT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_calendar_period_revisions ALTER COLUMN id SET DEFAULT nextval('public.payroll_calendar_period_revisions_id_seq'::regclass);


--
-- Name: payroll_calendar_periods id; Type: DEFAULT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_calendar_periods ALTER COLUMN id SET DEFAULT nextval('public.payroll_calendar_periods_id_seq'::regclass);


--
-- Name: payroll_cutoff_acknowledgements id; Type: DEFAULT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_cutoff_acknowledgements ALTER COLUMN id SET DEFAULT nextval('public.payroll_cutoff_acknowledgements_id_seq'::regclass);


--
-- Name: payroll_entry_processing_events id; Type: DEFAULT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_entry_processing_events ALTER COLUMN id SET DEFAULT nextval('public.payroll_entry_processing_events_id_seq'::regclass);


--
-- Name: payroll_integration_commands id; Type: DEFAULT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_integration_commands ALTER COLUMN id SET DEFAULT nextval('public.payroll_integration_commands_id_seq'::regclass);


--
-- Name: payroll_integration_grants id; Type: DEFAULT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_integration_grants ALTER COLUMN id SET DEFAULT nextval('public.payroll_integration_grants_id_seq'::regclass);


--
-- Name: payroll_late_hours_retirements id; Type: DEFAULT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_late_hours_retirements ALTER COLUMN id SET DEFAULT nextval('public.payroll_late_hours_retirements_id_seq'::regclass);


--
-- Name: payroll_lock_rollouts id; Type: DEFAULT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_lock_rollouts ALTER COLUMN id SET DEFAULT nextval('public.payroll_lock_rollouts_id_seq'::regclass);


--
-- Name: payroll_manual_allocation_events id; Type: DEFAULT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_manual_allocation_events ALTER COLUMN id SET DEFAULT nextval('public.payroll_manual_allocation_events_id_seq'::regclass);


--
-- Name: payroll_manual_allocation_revisions id; Type: DEFAULT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_manual_allocation_revisions ALTER COLUMN id SET DEFAULT nextval('public.payroll_manual_allocation_revisions_id_seq'::regclass);


--
-- Name: payroll_manual_allocations id; Type: DEFAULT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_manual_allocations ALTER COLUMN id SET DEFAULT nextval('public.payroll_manual_allocations_id_seq'::regclass);


--
-- Name: payroll_obligation_corrections id; Type: DEFAULT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_obligation_corrections ALTER COLUMN id SET DEFAULT nextval('public.payroll_obligation_corrections_id_seq'::regclass);


--
-- Name: payroll_outbox_events id; Type: DEFAULT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_outbox_events ALTER COLUMN id SET DEFAULT nextval('public.payroll_outbox_events_id_seq'::regclass);


--
-- Name: payroll_payment_attestation_events id; Type: DEFAULT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_payment_attestation_events ALTER COLUMN id SET DEFAULT nextval('public.payroll_payment_attestation_events_id_seq'::regclass);


--
-- Name: payroll_payment_attestations id; Type: DEFAULT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_payment_attestations ALTER COLUMN id SET DEFAULT nextval('public.payroll_payment_attestations_id_seq'::regclass);


--
-- Name: payroll_period_ownership_fence_events id; Type: DEFAULT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_period_ownership_fence_events ALTER COLUMN id SET DEFAULT nextval('public.payroll_period_ownership_fence_events_id_seq'::regclass);


--
-- Name: payroll_period_ownership_fences id; Type: DEFAULT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_period_ownership_fences ALTER COLUMN id SET DEFAULT nextval('public.payroll_period_ownership_fences_id_seq'::regclass);


--
-- Name: payroll_settlement_case_events id; Type: DEFAULT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_settlement_case_events ALTER COLUMN id SET DEFAULT nextval('public.payroll_settlement_case_events_id_seq'::regclass);


--
-- Name: payroll_settlement_cases id; Type: DEFAULT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_settlement_cases ALTER COLUMN id SET DEFAULT nextval('public.payroll_settlement_cases_id_seq'::regclass);


--
-- Name: payroll_settlement_reconciliations id; Type: DEFAULT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_settlement_reconciliations ALTER COLUMN id SET DEFAULT nextval('public.payroll_settlement_reconciliations_id_seq'::regclass);


--
-- Name: payroll_time_entry_revisions id; Type: DEFAULT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_time_entry_revisions ALTER COLUMN id SET DEFAULT nextval('public.payroll_time_entry_revisions_id_seq'::regclass);


--
-- Name: report_exports id; Type: DEFAULT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.report_exports ALTER COLUMN id SET DEFAULT nextval('public.report_exports_id_seq'::regclass);


--
-- Name: review_batch_items id; Type: DEFAULT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.review_batch_items ALTER COLUMN id SET DEFAULT nextval('public.review_batch_items_id_seq'::regclass);


--
-- Name: review_batches id; Type: DEFAULT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.review_batches ALTER COLUMN id SET DEFAULT nextval('public.review_batches_id_seq'::regclass);


--
-- Name: schedule_time_presets id; Type: DEFAULT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.schedule_time_presets ALTER COLUMN id SET DEFAULT nextval('public.schedule_time_presets_id_seq'::regclass);


--
-- Name: schedules id; Type: DEFAULT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.schedules ALTER COLUMN id SET DEFAULT nextval('public.schedules_id_seq'::regclass);


--
-- Name: settings id; Type: DEFAULT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.settings ALTER COLUMN id SET DEFAULT nextval('public.settings_id_seq'::regclass);


--
-- Name: site_media id; Type: DEFAULT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.site_media ALTER COLUMN id SET DEFAULT nextval('public.site_media_id_seq'::regclass);


--
-- Name: solid_queue_blocked_executions id; Type: DEFAULT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.solid_queue_blocked_executions ALTER COLUMN id SET DEFAULT nextval('public.solid_queue_blocked_executions_id_seq'::regclass);


--
-- Name: solid_queue_claimed_executions id; Type: DEFAULT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.solid_queue_claimed_executions ALTER COLUMN id SET DEFAULT nextval('public.solid_queue_claimed_executions_id_seq'::regclass);


--
-- Name: solid_queue_failed_executions id; Type: DEFAULT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.solid_queue_failed_executions ALTER COLUMN id SET DEFAULT nextval('public.solid_queue_failed_executions_id_seq'::regclass);


--
-- Name: solid_queue_jobs id; Type: DEFAULT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.solid_queue_jobs ALTER COLUMN id SET DEFAULT nextval('public.solid_queue_jobs_id_seq'::regclass);


--
-- Name: solid_queue_pauses id; Type: DEFAULT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.solid_queue_pauses ALTER COLUMN id SET DEFAULT nextval('public.solid_queue_pauses_id_seq'::regclass);


--
-- Name: solid_queue_processes id; Type: DEFAULT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.solid_queue_processes ALTER COLUMN id SET DEFAULT nextval('public.solid_queue_processes_id_seq'::regclass);


--
-- Name: solid_queue_ready_executions id; Type: DEFAULT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.solid_queue_ready_executions ALTER COLUMN id SET DEFAULT nextval('public.solid_queue_ready_executions_id_seq'::regclass);


--
-- Name: solid_queue_recurring_executions id; Type: DEFAULT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.solid_queue_recurring_executions ALTER COLUMN id SET DEFAULT nextval('public.solid_queue_recurring_executions_id_seq'::regclass);


--
-- Name: solid_queue_recurring_tasks id; Type: DEFAULT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.solid_queue_recurring_tasks ALTER COLUMN id SET DEFAULT nextval('public.solid_queue_recurring_tasks_id_seq'::regclass);


--
-- Name: solid_queue_scheduled_executions id; Type: DEFAULT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.solid_queue_scheduled_executions ALTER COLUMN id SET DEFAULT nextval('public.solid_queue_scheduled_executions_id_seq'::regclass);


--
-- Name: solid_queue_semaphores id; Type: DEFAULT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.solid_queue_semaphores ALTER COLUMN id SET DEFAULT nextval('public.solid_queue_semaphores_id_seq'::regclass);


--
-- Name: time_categories id; Type: DEFAULT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.time_categories ALTER COLUMN id SET DEFAULT nextval('public.time_categories_id_seq'::regclass);


--
-- Name: time_entries id; Type: DEFAULT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.time_entries ALTER COLUMN id SET DEFAULT nextval('public.time_entries_id_seq'::regclass);


--
-- Name: time_entry_breaks id; Type: DEFAULT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.time_entry_breaks ALTER COLUMN id SET DEFAULT nextval('public.time_entry_breaks_id_seq'::regclass);


--
-- Name: user_approval_groups id; Type: DEFAULT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.user_approval_groups ALTER COLUMN id SET DEFAULT nextval('public.user_approval_groups_id_seq'::regclass);


--
-- Name: user_time_categories id; Type: DEFAULT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.user_time_categories ALTER COLUMN id SET DEFAULT nextval('public.user_time_categories_id_seq'::regclass);


--
-- Name: users id; Type: DEFAULT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.users ALTER COLUMN id SET DEFAULT nextval('public.users_id_seq'::regclass);


--
-- Name: active_storage_attachments active_storage_attachments_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.active_storage_attachments
    ADD CONSTRAINT active_storage_attachments_pkey PRIMARY KEY (id);


--
-- Name: active_storage_blobs active_storage_blobs_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.active_storage_blobs
    ADD CONSTRAINT active_storage_blobs_pkey PRIMARY KEY (id);


--
-- Name: active_storage_variant_records active_storage_variant_records_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.active_storage_variant_records
    ADD CONSTRAINT active_storage_variant_records_pkey PRIMARY KEY (id);


--
-- Name: ar_internal_metadata ar_internal_metadata_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.ar_internal_metadata
    ADD CONSTRAINT ar_internal_metadata_pkey PRIMARY KEY (key);


--
-- Name: audit_logs audit_logs_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.audit_logs
    ADD CONSTRAINT audit_logs_pkey PRIMARY KEY (id);


--
-- Name: employee_pay_rates employee_pay_rates_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.employee_pay_rates
    ADD CONSTRAINT employee_pay_rates_pkey PRIMARY KEY (id);


--
-- Name: kiosk_device_sessions kiosk_device_sessions_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.kiosk_device_sessions
    ADD CONSTRAINT kiosk_device_sessions_pkey PRIMARY KEY (id);


--
-- Name: leave_requests leave_requests_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.leave_requests
    ADD CONSTRAINT leave_requests_pkey PRIMARY KEY (id);


--
-- Name: pay_document_deliveries pay_document_deliveries_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.pay_document_deliveries
    ADD CONSTRAINT pay_document_deliveries_pkey PRIMARY KEY (id);


--
-- Name: pay_document_downloads pay_document_downloads_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.pay_document_downloads
    ADD CONSTRAINT pay_document_downloads_pkey PRIMARY KEY (id);


--
-- Name: pay_document_items pay_document_items_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.pay_document_items
    ADD CONSTRAINT pay_document_items_pkey PRIMARY KEY (id);


--
-- Name: pay_document_requests pay_document_requests_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.pay_document_requests
    ADD CONSTRAINT pay_document_requests_pkey PRIMARY KEY (id);


--
-- Name: payroll_account_link_sessions payroll_account_link_sessions_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_account_link_sessions
    ADD CONSTRAINT payroll_account_link_sessions_pkey PRIMARY KEY (id);


--
-- Name: payroll_account_links payroll_account_links_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_account_links
    ADD CONSTRAINT payroll_account_links_pkey PRIMARY KEY (id);


--
-- Name: payroll_batch_entries payroll_batch_entries_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_batch_entries
    ADD CONSTRAINT payroll_batch_entries_pkey PRIMARY KEY (id);


--
-- Name: payroll_batch_exclusions payroll_batch_exclusions_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_batch_exclusions
    ADD CONSTRAINT payroll_batch_exclusions_pkey PRIMARY KEY (id);


--
-- Name: payroll_batch_processing_events payroll_batch_processing_events_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_batch_processing_events
    ADD CONSTRAINT payroll_batch_processing_events_pkey PRIMARY KEY (id);


--
-- Name: payroll_batch_supersessions payroll_batch_supersessions_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_batch_supersessions
    ADD CONSTRAINT payroll_batch_supersessions_pkey PRIMARY KEY (id);


--
-- Name: payroll_batches payroll_batches_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_batches
    ADD CONSTRAINT payroll_batches_pkey PRIMARY KEY (id);


--
-- Name: payroll_calendar_period_revisions payroll_calendar_period_revisions_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_calendar_period_revisions
    ADD CONSTRAINT payroll_calendar_period_revisions_pkey PRIMARY KEY (id);


--
-- Name: payroll_calendar_periods payroll_calendar_periods_no_overlap; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_calendar_periods
    ADD CONSTRAINT payroll_calendar_periods_no_overlap EXCLUDE USING gist (daterange(start_date, end_date, '[]'::text) WITH &&);


--
-- Name: payroll_calendar_periods payroll_calendar_periods_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_calendar_periods
    ADD CONSTRAINT payroll_calendar_periods_pkey PRIMARY KEY (id);


--
-- Name: payroll_cutoff_acknowledgements payroll_cutoff_acknowledgements_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_cutoff_acknowledgements
    ADD CONSTRAINT payroll_cutoff_acknowledgements_pkey PRIMARY KEY (id);


--
-- Name: payroll_entry_processing_events payroll_entry_processing_events_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_entry_processing_events
    ADD CONSTRAINT payroll_entry_processing_events_pkey PRIMARY KEY (id);


--
-- Name: payroll_integration_commands payroll_integration_commands_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_integration_commands
    ADD CONSTRAINT payroll_integration_commands_pkey PRIMARY KEY (id);


--
-- Name: payroll_integration_grants payroll_integration_grants_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_integration_grants
    ADD CONSTRAINT payroll_integration_grants_pkey PRIMARY KEY (id);


--
-- Name: payroll_late_hours_retirements payroll_late_hours_retirements_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_late_hours_retirements
    ADD CONSTRAINT payroll_late_hours_retirements_pkey PRIMARY KEY (id);


--
-- Name: payroll_lock_rollouts payroll_lock_rollouts_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_lock_rollouts
    ADD CONSTRAINT payroll_lock_rollouts_pkey PRIMARY KEY (id);


--
-- Name: payroll_manual_allocation_events payroll_manual_allocation_events_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_manual_allocation_events
    ADD CONSTRAINT payroll_manual_allocation_events_pkey PRIMARY KEY (id);


--
-- Name: payroll_manual_allocation_revisions payroll_manual_allocation_revisions_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_manual_allocation_revisions
    ADD CONSTRAINT payroll_manual_allocation_revisions_pkey PRIMARY KEY (id);


--
-- Name: payroll_manual_allocations payroll_manual_allocations_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_manual_allocations
    ADD CONSTRAINT payroll_manual_allocations_pkey PRIMARY KEY (id);


--
-- Name: payroll_obligation_corrections payroll_obligation_corrections_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_obligation_corrections
    ADD CONSTRAINT payroll_obligation_corrections_pkey PRIMARY KEY (id);


--
-- Name: payroll_outbox_events payroll_outbox_events_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_outbox_events
    ADD CONSTRAINT payroll_outbox_events_pkey PRIMARY KEY (id);


--
-- Name: payroll_payment_attestation_events payroll_payment_attestation_events_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_payment_attestation_events
    ADD CONSTRAINT payroll_payment_attestation_events_pkey PRIMARY KEY (id);


--
-- Name: payroll_payment_attestations payroll_payment_attestations_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_payment_attestations
    ADD CONSTRAINT payroll_payment_attestations_pkey PRIMARY KEY (id);


--
-- Name: payroll_period_ownership_fence_events payroll_period_ownership_fence_events_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_period_ownership_fence_events
    ADD CONSTRAINT payroll_period_ownership_fence_events_pkey PRIMARY KEY (id);


--
-- Name: payroll_period_ownership_fences payroll_period_ownership_fences_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_period_ownership_fences
    ADD CONSTRAINT payroll_period_ownership_fences_pkey PRIMARY KEY (id);


--
-- Name: payroll_settlement_case_events payroll_settlement_case_events_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_settlement_case_events
    ADD CONSTRAINT payroll_settlement_case_events_pkey PRIMARY KEY (id);


--
-- Name: payroll_settlement_cases payroll_settlement_cases_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_settlement_cases
    ADD CONSTRAINT payroll_settlement_cases_pkey PRIMARY KEY (id);


--
-- Name: payroll_settlement_reconciliations payroll_settlement_reconciliations_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_settlement_reconciliations
    ADD CONSTRAINT payroll_settlement_reconciliations_pkey PRIMARY KEY (id);


--
-- Name: payroll_time_entry_revisions payroll_time_entry_revisions_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_time_entry_revisions
    ADD CONSTRAINT payroll_time_entry_revisions_pkey PRIMARY KEY (id);


--
-- Name: report_exports report_exports_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.report_exports
    ADD CONSTRAINT report_exports_pkey PRIMARY KEY (id);


--
-- Name: review_batch_items review_batch_items_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.review_batch_items
    ADD CONSTRAINT review_batch_items_pkey PRIMARY KEY (id);


--
-- Name: review_batches review_batches_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.review_batches
    ADD CONSTRAINT review_batches_pkey PRIMARY KEY (id);


--
-- Name: schedule_time_presets schedule_time_presets_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.schedule_time_presets
    ADD CONSTRAINT schedule_time_presets_pkey PRIMARY KEY (id);


--
-- Name: schedules schedules_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.schedules
    ADD CONSTRAINT schedules_pkey PRIMARY KEY (id);


--
-- Name: schema_migrations schema_migrations_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.schema_migrations
    ADD CONSTRAINT schema_migrations_pkey PRIMARY KEY (version);


--
-- Name: settings settings_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.settings
    ADD CONSTRAINT settings_pkey PRIMARY KEY (id);


--
-- Name: site_media site_media_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.site_media
    ADD CONSTRAINT site_media_pkey PRIMARY KEY (id);


--
-- Name: solid_queue_blocked_executions solid_queue_blocked_executions_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.solid_queue_blocked_executions
    ADD CONSTRAINT solid_queue_blocked_executions_pkey PRIMARY KEY (id);


--
-- Name: solid_queue_claimed_executions solid_queue_claimed_executions_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.solid_queue_claimed_executions
    ADD CONSTRAINT solid_queue_claimed_executions_pkey PRIMARY KEY (id);


--
-- Name: solid_queue_failed_executions solid_queue_failed_executions_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.solid_queue_failed_executions
    ADD CONSTRAINT solid_queue_failed_executions_pkey PRIMARY KEY (id);


--
-- Name: solid_queue_jobs solid_queue_jobs_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.solid_queue_jobs
    ADD CONSTRAINT solid_queue_jobs_pkey PRIMARY KEY (id);


--
-- Name: solid_queue_pauses solid_queue_pauses_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.solid_queue_pauses
    ADD CONSTRAINT solid_queue_pauses_pkey PRIMARY KEY (id);


--
-- Name: solid_queue_processes solid_queue_processes_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.solid_queue_processes
    ADD CONSTRAINT solid_queue_processes_pkey PRIMARY KEY (id);


--
-- Name: solid_queue_ready_executions solid_queue_ready_executions_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.solid_queue_ready_executions
    ADD CONSTRAINT solid_queue_ready_executions_pkey PRIMARY KEY (id);


--
-- Name: solid_queue_recurring_executions solid_queue_recurring_executions_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.solid_queue_recurring_executions
    ADD CONSTRAINT solid_queue_recurring_executions_pkey PRIMARY KEY (id);


--
-- Name: solid_queue_recurring_tasks solid_queue_recurring_tasks_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.solid_queue_recurring_tasks
    ADD CONSTRAINT solid_queue_recurring_tasks_pkey PRIMARY KEY (id);


--
-- Name: solid_queue_scheduled_executions solid_queue_scheduled_executions_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.solid_queue_scheduled_executions
    ADD CONSTRAINT solid_queue_scheduled_executions_pkey PRIMARY KEY (id);


--
-- Name: solid_queue_semaphores solid_queue_semaphores_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.solid_queue_semaphores
    ADD CONSTRAINT solid_queue_semaphores_pkey PRIMARY KEY (id);


--
-- Name: time_categories time_categories_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.time_categories
    ADD CONSTRAINT time_categories_pkey PRIMARY KEY (id);


--
-- Name: time_entries time_entries_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.time_entries
    ADD CONSTRAINT time_entries_pkey PRIMARY KEY (id);


--
-- Name: time_entry_breaks time_entry_breaks_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.time_entry_breaks
    ADD CONSTRAINT time_entry_breaks_pkey PRIMARY KEY (id);


--
-- Name: user_approval_groups user_approval_groups_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.user_approval_groups
    ADD CONSTRAINT user_approval_groups_pkey PRIMARY KEY (id);


--
-- Name: user_time_categories user_time_categories_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.user_time_categories
    ADD CONSTRAINT user_time_categories_pkey PRIMARY KEY (id);


--
-- Name: users users_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.users
    ADD CONSTRAINT users_pkey PRIMARY KEY (id);


--
-- Name: idx_attestation_resolved_allocation; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_attestation_resolved_allocation ON public.payroll_payment_attestations USING btree (resolved_manual_allocation_id);


--
-- Name: idx_attestation_resolved_issue; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_attestation_resolved_issue ON public.payroll_payment_attestations USING btree (resolved_issued_event_id);


--
-- Name: idx_employee_pay_rates_user_category; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX idx_employee_pay_rates_user_category ON public.employee_pay_rates USING btree (user_id, time_category_id);


--
-- Name: idx_manual_allocation_revisions_recording; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_manual_allocation_revisions_recording ON public.payroll_manual_allocation_revisions USING btree (payroll_manual_allocation_id, recorded_at, id);


--
-- Name: idx_on_export_type_start_date_end_date_1234e92c05; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_on_export_type_start_date_end_date_1234e92c05 ON public.report_exports USING btree (export_type, start_date, end_date);


--
-- Name: idx_on_payroll_calendar_period_id_cd4132c85f; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_on_payroll_calendar_period_id_cd4132c85f ON public.payroll_batch_supersessions USING btree (payroll_calendar_period_id);


--
-- Name: idx_on_payroll_calendar_period_id_e911df0764; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_on_payroll_calendar_period_id_e911df0764 ON public.payroll_cutoff_acknowledgements USING btree (payroll_calendar_period_id);


--
-- Name: idx_on_payroll_obligation_correction_id_5d3cc0406a; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_on_payroll_obligation_correction_id_5d3cc0406a ON public.payroll_entry_processing_events USING btree (payroll_obligation_correction_id);


--
-- Name: idx_on_source_time_entry_id_896f0d23b5; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_on_source_time_entry_id_896f0d23b5 ON public.payroll_manual_allocation_revisions USING btree (source_time_entry_id);


--
-- Name: idx_payment_attestations_current_entry; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX idx_payment_attestations_current_entry ON public.payroll_payment_attestations USING btree (time_entry_id) WHERE ((status)::text <> 'retracted'::text);


--
-- Name: idx_payroll_account_links_external_actor; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX idx_payroll_account_links_external_actor ON public.payroll_account_links USING btree (external_system, external_actor_id);


--
-- Name: idx_payroll_account_links_external_user; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX idx_payroll_account_links_external_user ON public.payroll_account_links USING btree (external_system, user_id);


--
-- Name: idx_payroll_batch_processing_events_status; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_payroll_batch_processing_events_status ON public.payroll_batch_processing_events USING btree (payroll_batch_id, status, occurred_at);


--
-- Name: idx_payroll_calendar_periods_due; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_payroll_calendar_periods_due ON public.payroll_calendar_periods USING btree (status, cutoff_at, next_finalization_attempt_at);


--
-- Name: idx_payroll_calendar_periods_external_id; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX idx_payroll_calendar_periods_external_id ON public.payroll_calendar_periods USING btree (external_pay_period_id);


--
-- Name: idx_payroll_calendar_revisions_period; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_payroll_calendar_revisions_period ON public.payroll_calendar_period_revisions USING btree (payroll_calendar_period_id);


--
-- Name: idx_payroll_calendar_revisions_period_version; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX idx_payroll_calendar_revisions_period_version ON public.payroll_calendar_period_revisions USING btree (payroll_calendar_period_id, schedule_version);


--
-- Name: idx_payroll_calendar_revisions_publication; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX idx_payroll_calendar_revisions_publication ON public.payroll_calendar_period_revisions USING btree (publication_id);


--
-- Name: idx_payroll_commands_target; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_payroll_commands_target ON public.payroll_integration_commands USING btree (target_type, target_id);


--
-- Name: idx_payroll_entry_events_payable_line; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_payroll_entry_events_payable_line ON public.payroll_entry_processing_events USING btree (payroll_batch_id, source_time_entry_id, source_line_key, occurred_at);


--
-- Name: idx_payroll_entry_processing_events_batch_status; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_payroll_entry_processing_events_batch_status ON public.payroll_entry_processing_events USING btree (payroll_batch_id, status, occurred_at);


--
-- Name: idx_payroll_entry_processing_events_entry_time; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_payroll_entry_processing_events_entry_time ON public.payroll_entry_processing_events USING btree (source_time_entry_id, occurred_at);


--
-- Name: idx_payroll_outbox_due; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_payroll_outbox_due ON public.payroll_outbox_events USING btree (delivery_status, next_delivery_attempt_at, delivery_enqueued_until);


--
-- Name: idx_payroll_outbox_period; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_payroll_outbox_period ON public.payroll_outbox_events USING btree (payroll_calendar_period_id);


--
-- Name: idx_payroll_pof_updated_by; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_payroll_pof_updated_by ON public.payroll_period_ownership_fences USING btree (updated_by_user_id);


--
-- Name: idx_payroll_pofe_actor; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_payroll_pofe_actor ON public.payroll_period_ownership_fence_events USING btree (actor_user_id);


--
-- Name: idx_payroll_pofe_created_at; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_payroll_pofe_created_at ON public.payroll_period_ownership_fence_events USING btree (created_at);


--
-- Name: idx_payroll_pofe_fence_time; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_payroll_pofe_fence_time ON public.payroll_period_ownership_fence_events USING btree (fence_id, created_at);


--
-- Name: idx_payroll_pofe_request; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX idx_payroll_pofe_request ON public.payroll_period_ownership_fence_events USING btree (request_id);


--
-- Name: idx_payroll_settlement_case_events_case; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_payroll_settlement_case_events_case ON public.payroll_settlement_case_events USING btree (payroll_settlement_case_id);


--
-- Name: idx_payroll_settlement_case_events_timeline; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_payroll_settlement_case_events_timeline ON public.payroll_settlement_case_events USING btree (payroll_settlement_case_id, occurred_at);


--
-- Name: idx_payroll_settlement_cases_active_origin_entry; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX idx_payroll_settlement_cases_active_origin_entry ON public.payroll_settlement_cases USING btree (origin_payroll_batch_id, source_time_entry_id) WHERE ((status)::text = ANY (ARRAY[('open'::character varying)::text, ('scheduled'::character varying)::text, ('in_payroll'::character varying)::text]));


--
-- Name: idx_payroll_settlement_cases_included_batch; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_payroll_settlement_cases_included_batch ON public.payroll_settlement_cases USING btree (included_payroll_batch_id);


--
-- Name: idx_payroll_settlement_cases_origin_exclusion_unique; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX idx_payroll_settlement_cases_origin_exclusion_unique ON public.payroll_settlement_cases USING btree (origin_payroll_batch_exclusion_id) WHERE (origin_payroll_batch_exclusion_id IS NOT NULL);


--
-- Name: idx_payroll_settlement_cases_synthetic_origin_unique; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX idx_payroll_settlement_cases_synthetic_origin_unique ON public.payroll_settlement_cases USING btree (origin_payroll_batch_id, source_time_entry_id, origin_reason, source_time_entry_version) WHERE (origin_payroll_batch_exclusion_id IS NULL);


--
-- Name: idx_payroll_settlement_cases_target_period; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_payroll_settlement_cases_target_period ON public.payroll_settlement_cases USING btree (target_payroll_calendar_period_id);


--
-- Name: idx_payroll_settlement_cases_work_queue; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_payroll_settlement_cases_work_queue ON public.payroll_settlement_cases USING btree (status, action_due_on);


--
-- Name: idx_payroll_settlement_reconciliations_period; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX idx_payroll_settlement_reconciliations_period ON public.payroll_settlement_reconciliations USING btree (payroll_calendar_period_id);


--
-- Name: idx_payroll_time_entry_revisions_entry_time; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_payroll_time_entry_revisions_entry_time ON public.payroll_time_entry_revisions USING btree (source_time_entry_id, recorded_at, id);


--
-- Name: idx_payroll_time_entry_revisions_user_work_time; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_payroll_time_entry_revisions_user_work_time ON public.payroll_time_entry_revisions USING btree (source_user_id, source_work_date, recorded_at);


--
-- Name: idx_time_entries_legacy_payable_history; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_time_entries_legacy_payable_history ON public.time_entries USING btree (work_date, id) WHERE (((status)::text = 'completed'::text) AND ((approval_status)::text = 'approved'::text));


--
-- Name: idx_time_entries_user_date; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_time_entries_user_date ON public.time_entries USING btree (user_id, work_date);


--
-- Name: idx_time_entries_user_date_method; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_time_entries_user_date_method ON public.time_entries USING btree (user_id, work_date, entry_method);


--
-- Name: index_active_storage_attachments_on_blob_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_active_storage_attachments_on_blob_id ON public.active_storage_attachments USING btree (blob_id);


--
-- Name: index_active_storage_attachments_uniqueness; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX index_active_storage_attachments_uniqueness ON public.active_storage_attachments USING btree (record_type, record_id, name, blob_id);


--
-- Name: index_active_storage_blobs_on_key; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX index_active_storage_blobs_on_key ON public.active_storage_blobs USING btree (key);


--
-- Name: index_active_storage_variant_records_uniqueness; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX index_active_storage_variant_records_uniqueness ON public.active_storage_variant_records USING btree (blob_id, variation_digest);


--
-- Name: index_audit_logs_on_action; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_audit_logs_on_action ON public.audit_logs USING btree (action);


--
-- Name: index_audit_logs_on_action_and_session_fingerprint; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX index_audit_logs_on_action_and_session_fingerprint ON public.audit_logs USING btree (action, session_fingerprint) WHERE (session_fingerprint IS NOT NULL);


--
-- Name: index_audit_logs_on_action_trigram; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_audit_logs_on_action_trigram ON public.audit_logs USING gin (action public.gin_trgm_ops);


--
-- Name: index_audit_logs_on_actor_and_occurred_at; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_audit_logs_on_actor_and_occurred_at ON public.audit_logs USING btree (user_id, occurred_at);


--
-- Name: index_audit_logs_on_actor_email_trigram; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_audit_logs_on_actor_email_trigram ON public.audit_logs USING gin (actor_email public.gin_trgm_ops);


--
-- Name: index_audit_logs_on_actor_name_trigram; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_audit_logs_on_actor_name_trigram ON public.audit_logs USING gin (actor_name public.gin_trgm_ops);


--
-- Name: index_audit_logs_on_auditable_type_and_auditable_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_audit_logs_on_auditable_type_and_auditable_id ON public.audit_logs USING btree (auditable_type, auditable_id);


--
-- Name: index_audit_logs_on_auditable_type_trigram; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_audit_logs_on_auditable_type_trigram ON public.audit_logs USING gin (auditable_type public.gin_trgm_ops);


--
-- Name: index_audit_logs_on_category_and_occurred_at; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_audit_logs_on_category_and_occurred_at ON public.audit_logs USING btree (event_category, occurred_at);


--
-- Name: index_audit_logs_on_correlation_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_audit_logs_on_correlation_id ON public.audit_logs USING btree (correlation_id);


--
-- Name: index_audit_logs_on_created_at; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_audit_logs_on_created_at ON public.audit_logs USING btree (created_at);


--
-- Name: index_audit_logs_on_normalized_type_trigram; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_audit_logs_on_normalized_type_trigram ON public.audit_logs USING gin (lower(replace(replace((auditable_type)::text, '_'::text, ''::text), ' '::text, ''::text)) public.gin_trgm_ops);


--
-- Name: index_audit_logs_on_occurred_at_and_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_audit_logs_on_occurred_at_and_id ON public.audit_logs USING btree (occurred_at, id);


--
-- Name: index_audit_logs_on_request_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_audit_logs_on_request_id ON public.audit_logs USING btree (request_id);


--
-- Name: index_audit_logs_on_subject_name_trigram; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_audit_logs_on_subject_name_trigram ON public.audit_logs USING gin (subject_name public.gin_trgm_ops);


--
-- Name: index_audit_logs_on_user_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_audit_logs_on_user_id ON public.audit_logs USING btree (user_id);


--
-- Name: index_employee_pay_rates_on_time_category_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_employee_pay_rates_on_time_category_id ON public.employee_pay_rates USING btree (time_category_id);


--
-- Name: index_employee_pay_rates_on_user_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_employee_pay_rates_on_user_id ON public.employee_pay_rates USING btree (user_id);


--
-- Name: index_kiosk_device_sessions_on_user_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_kiosk_device_sessions_on_user_id ON public.kiosk_device_sessions USING btree (user_id);


--
-- Name: index_late_hours_retirements_origin; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_late_hours_retirements_origin ON public.payroll_late_hours_retirements USING btree (origin_payroll_calendar_period_id);


--
-- Name: index_late_hours_retirements_target; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX index_late_hours_retirements_target ON public.payroll_late_hours_retirements USING btree (target_external_pay_period_id);


--
-- Name: index_leave_requests_on_cancelled_by_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_leave_requests_on_cancelled_by_id ON public.leave_requests USING btree (cancelled_by_id);


--
-- Name: index_leave_requests_on_reviewed_by_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_leave_requests_on_reviewed_by_id ON public.leave_requests USING btree (reviewed_by_id);


--
-- Name: index_leave_requests_on_status; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_leave_requests_on_status ON public.leave_requests USING btree (status);


--
-- Name: index_leave_requests_on_status_and_start_date; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_leave_requests_on_status_and_start_date ON public.leave_requests USING btree (status, start_date);


--
-- Name: index_leave_requests_on_user_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_leave_requests_on_user_id ON public.leave_requests USING btree (user_id);


--
-- Name: index_leave_requests_on_user_id_and_start_date; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_leave_requests_on_user_id_and_start_date ON public.leave_requests USING btree (user_id, start_date);


--
-- Name: index_manual_allocation_events_on_allocation; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_manual_allocation_events_on_allocation ON public.payroll_manual_allocation_events USING btree (payroll_manual_allocation_id);


--
-- Name: index_manual_allocations_on_entry_and_payroll_item; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX index_manual_allocations_on_entry_and_payroll_item ON public.payroll_manual_allocations USING btree (time_entry_id, external_payroll_item_id);


--
-- Name: index_manual_allocations_on_payroll_item; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_manual_allocations_on_payroll_item ON public.payroll_manual_allocations USING btree (external_pay_period_id, external_payroll_item_id);


--
-- Name: index_obligation_corrections_successor; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX index_obligation_corrections_successor ON public.payroll_obligation_corrections USING btree (payroll_batch_entry_id, external_system, successor_pay_period_id, successor_payroll_item_id);


--
-- Name: index_pay_document_deliveries_on_pay_document_request_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_pay_document_deliveries_on_pay_document_request_id ON public.pay_document_deliveries USING btree (pay_document_request_id);


--
-- Name: index_pay_document_deliveries_on_revoked_by_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_pay_document_deliveries_on_revoked_by_id ON public.pay_document_deliveries USING btree (revoked_by_id);


--
-- Name: index_pay_document_deliveries_on_sent_by_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_pay_document_deliveries_on_sent_by_id ON public.pay_document_deliveries USING btree (sent_by_id);


--
-- Name: index_pay_document_deliveries_on_sent_by_id_and_created_at; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_pay_document_deliveries_on_sent_by_id_and_created_at ON public.pay_document_deliveries USING btree (sent_by_id, created_at);


--
-- Name: index_pay_document_deliveries_on_token_digest; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX index_pay_document_deliveries_on_token_digest ON public.pay_document_deliveries USING btree (token_digest);


--
-- Name: index_pay_document_deliveries_on_user_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_pay_document_deliveries_on_user_id ON public.pay_document_deliveries USING btree (user_id);


--
-- Name: index_pay_document_deliveries_on_user_id_and_created_at; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_pay_document_deliveries_on_user_id_and_created_at ON public.pay_document_deliveries USING btree (user_id, created_at);


--
-- Name: index_pay_document_downloads_on_pay_document_delivery_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_pay_document_downloads_on_pay_document_delivery_id ON public.pay_document_downloads USING btree (pay_document_delivery_id);


--
-- Name: index_pay_document_downloads_on_pay_document_item_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_pay_document_downloads_on_pay_document_item_id ON public.pay_document_downloads USING btree (pay_document_item_id);


--
-- Name: index_pay_document_items_identity; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX index_pay_document_items_identity ON public.pay_document_items USING btree (pay_document_delivery_id, kind, reference);


--
-- Name: index_pay_document_items_on_pay_document_delivery_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_pay_document_items_on_pay_document_delivery_id ON public.pay_document_items USING btree (pay_document_delivery_id);


--
-- Name: index_pay_document_items_on_period_start_and_period_end; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_pay_document_items_on_period_start_and_period_end ON public.pay_document_items USING btree (period_start, period_end);


--
-- Name: index_pay_document_requests_on_resolved_by_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_pay_document_requests_on_resolved_by_id ON public.pay_document_requests USING btree (resolved_by_id);


--
-- Name: index_pay_document_requests_on_status_and_created_at; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_pay_document_requests_on_status_and_created_at ON public.pay_document_requests USING btree (status, created_at);


--
-- Name: index_pay_document_requests_on_user_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_pay_document_requests_on_user_id ON public.pay_document_requests USING btree (user_id);


--
-- Name: index_pay_document_requests_on_user_id_and_created_at; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_pay_document_requests_on_user_id_and_created_at ON public.pay_document_requests USING btree (user_id, created_at);


--
-- Name: index_payment_attestation_events_on_attestation; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_payment_attestation_events_on_attestation ON public.payroll_payment_attestation_events USING btree (payroll_payment_attestation_id);


--
-- Name: index_payroll_account_link_sessions_on_expires_at; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_payroll_account_link_sessions_on_expires_at ON public.payroll_account_link_sessions USING btree (expires_at);


--
-- Name: index_payroll_account_link_sessions_on_linked_user_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_payroll_account_link_sessions_on_linked_user_id ON public.payroll_account_link_sessions USING btree (linked_user_id);


--
-- Name: index_payroll_account_link_sessions_on_token_digest; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX index_payroll_account_link_sessions_on_token_digest ON public.payroll_account_link_sessions USING btree (token_digest);


--
-- Name: index_payroll_account_links_on_user_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_payroll_account_links_on_user_id ON public.payroll_account_links USING btree (user_id);


--
-- Name: index_payroll_batch_entries_on_batch_source_line; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX index_payroll_batch_entries_on_batch_source_line ON public.payroll_batch_entries USING btree (payroll_batch_id, source_time_entry_id, line_key);


--
-- Name: index_payroll_batch_entries_on_payroll_batch_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_payroll_batch_entries_on_payroll_batch_id ON public.payroll_batch_entries USING btree (payroll_batch_id);


--
-- Name: index_payroll_batch_entries_on_source_time_entry_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_payroll_batch_entries_on_source_time_entry_id ON public.payroll_batch_entries USING btree (source_time_entry_id);


--
-- Name: index_payroll_batch_entries_on_source_user_uuid; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_payroll_batch_entries_on_source_user_uuid ON public.payroll_batch_entries USING btree (source_user_uuid);


--
-- Name: index_payroll_batch_entries_on_user_and_week; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_payroll_batch_entries_on_user_and_week ON public.payroll_batch_entries USING btree (source_user_id, week_start);


--
-- Name: index_payroll_batch_exclusions_on_batch_source_reason; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX index_payroll_batch_exclusions_on_batch_source_reason ON public.payroll_batch_exclusions USING btree (payroll_batch_id, source_time_entry_id, reason);


--
-- Name: index_payroll_batch_exclusions_on_payroll_batch_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_payroll_batch_exclusions_on_payroll_batch_id ON public.payroll_batch_exclusions USING btree (payroll_batch_id);


--
-- Name: index_payroll_batch_exclusions_on_source_time_entry_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_payroll_batch_exclusions_on_source_time_entry_id ON public.payroll_batch_exclusions USING btree (source_time_entry_id);


--
-- Name: index_payroll_batch_exclusions_on_source_user_uuid; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_payroll_batch_exclusions_on_source_user_uuid ON public.payroll_batch_exclusions USING btree (source_user_uuid);


--
-- Name: index_payroll_batch_processing_events_on_event_id; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX index_payroll_batch_processing_events_on_event_id ON public.payroll_batch_processing_events USING btree (event_id);


--
-- Name: index_payroll_batch_processing_events_on_payroll_batch_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_payroll_batch_processing_events_on_payroll_batch_id ON public.payroll_batch_processing_events USING btree (payroll_batch_id);


--
-- Name: index_payroll_batch_supersessions_on_payroll_batch_id; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX index_payroll_batch_supersessions_on_payroll_batch_id ON public.payroll_batch_supersessions USING btree (payroll_batch_id);


--
-- Name: index_payroll_batch_supersessions_on_publication_id; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX index_payroll_batch_supersessions_on_publication_id ON public.payroll_batch_supersessions USING btree (publication_id);


--
-- Name: index_payroll_batch_supersessions_on_reopen_id; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX index_payroll_batch_supersessions_on_reopen_id ON public.payroll_batch_supersessions USING btree (reopen_id);


--
-- Name: index_payroll_batches_on_cutoff_at; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_payroll_batches_on_cutoff_at ON public.payroll_batches USING btree (cutoff_at);


--
-- Name: index_payroll_batches_on_dates_and_reopen_generation; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX index_payroll_batches_on_dates_and_reopen_generation ON public.payroll_batches USING btree (start_date, end_date, reopen_generation) WHERE (COALESCE((payload ->> 'purpose'::text), 'regular'::text) = 'regular'::text);


--
-- Name: index_payroll_batches_on_finalized_by_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_payroll_batches_on_finalized_by_id ON public.payroll_batches USING btree (finalized_by_id);


--
-- Name: index_payroll_batches_on_public_id; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX index_payroll_batches_on_public_id ON public.payroll_batches USING btree (public_id);


--
-- Name: index_payroll_batches_supplemental_target; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX index_payroll_batches_supplemental_target ON public.payroll_batches USING btree (((payload ->> 'target_external_pay_period_id'::text))) WHERE ((payload ->> 'purpose'::text) = 'supplemental'::text);


--
-- Name: index_payroll_calendar_periods_on_payroll_batch_id; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX index_payroll_calendar_periods_on_payroll_batch_id ON public.payroll_calendar_periods USING btree (payroll_batch_id);


--
-- Name: index_payroll_cutoff_ack_identity; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX index_payroll_cutoff_ack_identity ON public.payroll_cutoff_acknowledgements USING btree (user_id, payroll_calendar_period_id, publication_id, publication_version, stage);


--
-- Name: index_payroll_cutoff_acknowledgements_on_user_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_payroll_cutoff_acknowledgements_on_user_id ON public.payroll_cutoff_acknowledgements USING btree (user_id);


--
-- Name: index_payroll_entry_processing_events_on_event_id; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX index_payroll_entry_processing_events_on_event_id ON public.payroll_entry_processing_events USING btree (event_id);


--
-- Name: index_payroll_entry_processing_events_on_payroll_batch_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_payroll_entry_processing_events_on_payroll_batch_id ON public.payroll_entry_processing_events USING btree (payroll_batch_id);


--
-- Name: index_payroll_integration_commands_on_actor_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_payroll_integration_commands_on_actor_id ON public.payroll_integration_commands USING btree (actor_id);


--
-- Name: index_payroll_integration_commands_on_command_id; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX index_payroll_integration_commands_on_command_id ON public.payroll_integration_commands USING btree (command_id);


--
-- Name: index_payroll_integration_grants_on_token_digest; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX index_payroll_integration_grants_on_token_digest ON public.payroll_integration_grants USING btree (token_digest);


--
-- Name: index_payroll_integration_grants_on_user_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_payroll_integration_grants_on_user_id ON public.payroll_integration_grants USING btree (user_id);


--
-- Name: index_payroll_late_hours_retirements_on_actor_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_payroll_late_hours_retirements_on_actor_id ON public.payroll_late_hours_retirements USING btree (actor_id);


--
-- Name: index_payroll_late_hours_retirements_on_original_command_id; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX index_payroll_late_hours_retirements_on_original_command_id ON public.payroll_late_hours_retirements USING btree (original_command_id);


--
-- Name: index_payroll_late_hours_retirements_on_payroll_batch_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_payroll_late_hours_retirements_on_payroll_batch_id ON public.payroll_late_hours_retirements USING btree (payroll_batch_id);


--
-- Name: index_payroll_manual_allocation_events_on_actor_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_payroll_manual_allocation_events_on_actor_id ON public.payroll_manual_allocation_events USING btree (actor_id);


--
-- Name: index_payroll_manual_allocations_on_recorded_by_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_payroll_manual_allocations_on_recorded_by_id ON public.payroll_manual_allocations USING btree (recorded_by_id);


--
-- Name: index_payroll_manual_allocations_on_time_category_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_payroll_manual_allocations_on_time_category_id ON public.payroll_manual_allocations USING btree (time_category_id);


--
-- Name: index_payroll_manual_allocations_on_time_entry_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_payroll_manual_allocations_on_time_entry_id ON public.payroll_manual_allocations USING btree (time_entry_id);


--
-- Name: index_payroll_manual_allocations_on_user_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_payroll_manual_allocations_on_user_id ON public.payroll_manual_allocations USING btree (user_id);


--
-- Name: index_payroll_obligation_corrections_on_command_id; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX index_payroll_obligation_corrections_on_command_id ON public.payroll_obligation_corrections USING btree (command_id);


--
-- Name: index_payroll_obligation_corrections_on_payroll_batch_entry_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_payroll_obligation_corrections_on_payroll_batch_entry_id ON public.payroll_obligation_corrections USING btree (payroll_batch_entry_id);


--
-- Name: index_payroll_obligation_corrections_on_predecessor_event_id; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX index_payroll_obligation_corrections_on_predecessor_event_id ON public.payroll_obligation_corrections USING btree (predecessor_event_id);


--
-- Name: index_payroll_outbox_events_on_event_id; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX index_payroll_outbox_events_on_event_id ON public.payroll_outbox_events USING btree (event_id);


--
-- Name: index_payroll_payment_attestation_events_on_actor_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_payroll_payment_attestation_events_on_actor_id ON public.payroll_payment_attestation_events USING btree (actor_id);


--
-- Name: index_payroll_payment_attestations_on_recorded_by_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_payroll_payment_attestations_on_recorded_by_id ON public.payroll_payment_attestations USING btree (recorded_by_id);


--
-- Name: index_payroll_payment_attestations_on_resolved_by_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_payroll_payment_attestations_on_resolved_by_id ON public.payroll_payment_attestations USING btree (resolved_by_id);


--
-- Name: index_payroll_payment_attestations_on_retracted_by_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_payroll_payment_attestations_on_retracted_by_id ON public.payroll_payment_attestations USING btree (retracted_by_id);


--
-- Name: index_payroll_payment_attestations_on_time_entry_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_payroll_payment_attestations_on_time_entry_id ON public.payroll_payment_attestations USING btree (time_entry_id);


--
-- Name: index_payroll_payment_attestations_on_user_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_payroll_payment_attestations_on_user_id ON public.payroll_payment_attestations USING btree (user_id);


--
-- Name: index_payroll_settlement_case_events_on_actor_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_payroll_settlement_case_events_on_actor_id ON public.payroll_settlement_case_events USING btree (actor_id);


--
-- Name: index_payroll_settlement_case_events_on_event_id; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX index_payroll_settlement_case_events_on_event_id ON public.payroll_settlement_case_events USING btree (event_id);


--
-- Name: index_payroll_settlement_cases_on_assigned_to_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_payroll_settlement_cases_on_assigned_to_id ON public.payroll_settlement_cases USING btree (assigned_to_id);


--
-- Name: index_payroll_settlement_cases_on_origin_payroll_batch_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_payroll_settlement_cases_on_origin_payroll_batch_id ON public.payroll_settlement_cases USING btree (origin_payroll_batch_id);


--
-- Name: index_payroll_settlement_cases_on_public_id; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX index_payroll_settlement_cases_on_public_id ON public.payroll_settlement_cases USING btree (public_id);


--
-- Name: index_payroll_settlement_cases_on_source_time_entry_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_payroll_settlement_cases_on_source_time_entry_id ON public.payroll_settlement_cases USING btree (source_time_entry_id);


--
-- Name: index_payroll_settlement_cases_on_supersedes_case_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_payroll_settlement_cases_on_supersedes_case_id ON public.payroll_settlement_cases USING btree (supersedes_case_id);


--
-- Name: index_report_exports_on_checksum; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_report_exports_on_checksum ON public.report_exports USING btree (checksum);


--
-- Name: index_report_exports_on_employee_ids; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_report_exports_on_employee_ids ON public.report_exports USING gin (employee_ids);


--
-- Name: index_report_exports_on_entry_ids; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_report_exports_on_entry_ids ON public.report_exports USING gin (entry_ids);


--
-- Name: index_report_exports_on_generated_by_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_report_exports_on_generated_by_id ON public.report_exports USING btree (generated_by_id);


--
-- Name: index_report_exports_on_protects_entries_and_state; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_report_exports_on_protects_entries_and_state ON public.report_exports USING btree (protects_entries, state);


--
-- Name: index_report_exports_on_public_id; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX index_report_exports_on_public_id ON public.report_exports USING btree (public_id);


--
-- Name: index_review_batch_items_on_review_batch_id_and_time_entry_id; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX index_review_batch_items_on_review_batch_id_and_time_entry_id ON public.review_batch_items USING btree (review_batch_id, time_entry_id);


--
-- Name: index_review_batch_items_on_time_entry_id_and_created_at; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_review_batch_items_on_time_entry_id_and_created_at ON public.review_batch_items USING btree (time_entry_id, created_at);


--
-- Name: index_review_batches_on_actor_id_and_idempotency_key; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX index_review_batches_on_actor_id_and_idempotency_key ON public.review_batches USING btree (actor_id, idempotency_key);


--
-- Name: index_review_batches_on_created_at; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_review_batches_on_created_at ON public.review_batches USING btree (created_at);


--
-- Name: index_review_batches_on_public_id; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX index_review_batches_on_public_id ON public.review_batches USING btree (public_id);


--
-- Name: index_schedule_time_presets_on_active; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_schedule_time_presets_on_active ON public.schedule_time_presets USING btree (active);


--
-- Name: index_schedule_time_presets_on_position; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_schedule_time_presets_on_position ON public.schedule_time_presets USING btree ("position");


--
-- Name: index_schedules_on_created_by_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_schedules_on_created_by_id ON public.schedules USING btree (created_by_id);


--
-- Name: index_schedules_on_user_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_schedules_on_user_id ON public.schedules USING btree (user_id);


--
-- Name: index_schedules_on_user_id_and_work_date; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_schedules_on_user_id_and_work_date ON public.schedules USING btree (user_id, work_date);


--
-- Name: index_schedules_on_work_date; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_schedules_on_work_date ON public.schedules USING btree (work_date);


--
-- Name: index_settings_on_key; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX index_settings_on_key ON public.settings USING btree (key);


--
-- Name: index_site_media_on_media_type; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_site_media_on_media_type ON public.site_media USING btree (media_type);


--
-- Name: index_site_media_on_placement; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_site_media_on_placement ON public.site_media USING btree (placement);


--
-- Name: index_site_media_on_placement_and_active_and_sort_order; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_site_media_on_placement_and_active_and_sort_order ON public.site_media USING btree (placement, active, sort_order);


--
-- Name: index_site_media_on_uploaded_by_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_site_media_on_uploaded_by_id ON public.site_media USING btree (uploaded_by_id);


--
-- Name: index_solid_queue_blocked_executions_for_maintenance; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_solid_queue_blocked_executions_for_maintenance ON public.solid_queue_blocked_executions USING btree (expires_at, concurrency_key);


--
-- Name: index_solid_queue_blocked_executions_for_release; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_solid_queue_blocked_executions_for_release ON public.solid_queue_blocked_executions USING btree (concurrency_key, priority, job_id);


--
-- Name: index_solid_queue_blocked_executions_on_job_id; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX index_solid_queue_blocked_executions_on_job_id ON public.solid_queue_blocked_executions USING btree (job_id);


--
-- Name: index_solid_queue_claimed_executions_on_job_id; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX index_solid_queue_claimed_executions_on_job_id ON public.solid_queue_claimed_executions USING btree (job_id);


--
-- Name: index_solid_queue_claimed_executions_on_process_id_and_job_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_solid_queue_claimed_executions_on_process_id_and_job_id ON public.solid_queue_claimed_executions USING btree (process_id, job_id);


--
-- Name: index_solid_queue_dispatch_all; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_solid_queue_dispatch_all ON public.solid_queue_scheduled_executions USING btree (scheduled_at, priority, job_id);


--
-- Name: index_solid_queue_failed_executions_on_job_id; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX index_solid_queue_failed_executions_on_job_id ON public.solid_queue_failed_executions USING btree (job_id);


--
-- Name: index_solid_queue_jobs_for_alerting; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_solid_queue_jobs_for_alerting ON public.solid_queue_jobs USING btree (scheduled_at, finished_at);


--
-- Name: index_solid_queue_jobs_for_filtering; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_solid_queue_jobs_for_filtering ON public.solid_queue_jobs USING btree (queue_name, finished_at);


--
-- Name: index_solid_queue_jobs_on_active_job_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_solid_queue_jobs_on_active_job_id ON public.solid_queue_jobs USING btree (active_job_id);


--
-- Name: index_solid_queue_jobs_on_class_name; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_solid_queue_jobs_on_class_name ON public.solid_queue_jobs USING btree (class_name);


--
-- Name: index_solid_queue_jobs_on_finished_at; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_solid_queue_jobs_on_finished_at ON public.solid_queue_jobs USING btree (finished_at);


--
-- Name: index_solid_queue_pauses_on_queue_name; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX index_solid_queue_pauses_on_queue_name ON public.solid_queue_pauses USING btree (queue_name);


--
-- Name: index_solid_queue_poll_all; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_solid_queue_poll_all ON public.solid_queue_ready_executions USING btree (priority, job_id);


--
-- Name: index_solid_queue_poll_by_queue; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_solid_queue_poll_by_queue ON public.solid_queue_ready_executions USING btree (queue_name, priority, job_id);


--
-- Name: index_solid_queue_processes_on_last_heartbeat_at; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_solid_queue_processes_on_last_heartbeat_at ON public.solid_queue_processes USING btree (last_heartbeat_at);


--
-- Name: index_solid_queue_processes_on_name_and_supervisor_id; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX index_solid_queue_processes_on_name_and_supervisor_id ON public.solid_queue_processes USING btree (name, supervisor_id);


--
-- Name: index_solid_queue_processes_on_supervisor_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_solid_queue_processes_on_supervisor_id ON public.solid_queue_processes USING btree (supervisor_id);


--
-- Name: index_solid_queue_ready_executions_on_job_id; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX index_solid_queue_ready_executions_on_job_id ON public.solid_queue_ready_executions USING btree (job_id);


--
-- Name: index_solid_queue_recurring_executions_on_job_id; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX index_solid_queue_recurring_executions_on_job_id ON public.solid_queue_recurring_executions USING btree (job_id);


--
-- Name: index_solid_queue_recurring_executions_on_task_key_and_run_at; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX index_solid_queue_recurring_executions_on_task_key_and_run_at ON public.solid_queue_recurring_executions USING btree (task_key, run_at);


--
-- Name: index_solid_queue_recurring_tasks_on_key; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX index_solid_queue_recurring_tasks_on_key ON public.solid_queue_recurring_tasks USING btree (key);


--
-- Name: index_solid_queue_recurring_tasks_on_static; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_solid_queue_recurring_tasks_on_static ON public.solid_queue_recurring_tasks USING btree (static);


--
-- Name: index_solid_queue_scheduled_executions_on_job_id; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX index_solid_queue_scheduled_executions_on_job_id ON public.solid_queue_scheduled_executions USING btree (job_id);


--
-- Name: index_solid_queue_semaphores_on_expires_at; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_solid_queue_semaphores_on_expires_at ON public.solid_queue_semaphores USING btree (expires_at);


--
-- Name: index_solid_queue_semaphores_on_key; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX index_solid_queue_semaphores_on_key ON public.solid_queue_semaphores USING btree (key);


--
-- Name: index_solid_queue_semaphores_on_key_and_value; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_solid_queue_semaphores_on_key_and_value ON public.solid_queue_semaphores USING btree (key, value);


--
-- Name: index_time_categories_on_key; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX index_time_categories_on_key ON public.time_categories USING btree (key);


--
-- Name: index_time_entries_on_approval_status; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_time_entries_on_approval_status ON public.time_entries USING btree (approval_status);


--
-- Name: index_time_entries_on_approved_by_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_time_entries_on_approved_by_id ON public.time_entries USING btree (approved_by_id);


--
-- Name: index_time_entries_on_clock_source; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_time_entries_on_clock_source ON public.time_entries USING btree (clock_source);


--
-- Name: index_time_entries_on_entry_method; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_time_entries_on_entry_method ON public.time_entries USING btree (entry_method);


--
-- Name: index_time_entries_on_overtime_approved_by_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_time_entries_on_overtime_approved_by_id ON public.time_entries USING btree (overtime_approved_by_id);


--
-- Name: index_time_entries_on_overtime_status; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_time_entries_on_overtime_status ON public.time_entries USING btree (overtime_status);


--
-- Name: index_time_entries_on_schedule_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_time_entries_on_schedule_id ON public.time_entries USING btree (schedule_id);


--
-- Name: index_time_entries_on_status; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_time_entries_on_status ON public.time_entries USING btree (status);


--
-- Name: index_time_entries_on_time_category_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_time_entries_on_time_category_id ON public.time_entries USING btree (time_category_id);


--
-- Name: index_time_entries_on_user_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_time_entries_on_user_id ON public.time_entries USING btree (user_id);


--
-- Name: index_time_entries_on_work_date; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_time_entries_on_work_date ON public.time_entries USING btree (work_date);


--
-- Name: index_time_entries_one_active_per_user; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX index_time_entries_one_active_per_user ON public.time_entries USING btree (user_id) WHERE ((status)::text = ANY (ARRAY[('clocked_in'::character varying)::text, ('on_break'::character varying)::text]));


--
-- Name: index_time_entry_breaks_on_time_entry_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_time_entry_breaks_on_time_entry_id ON public.time_entry_breaks USING btree (time_entry_id);


--
-- Name: index_time_entry_breaks_one_active_per_entry; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX index_time_entry_breaks_one_active_per_entry ON public.time_entry_breaks USING btree (time_entry_id) WHERE (end_time IS NULL);


--
-- Name: index_user_approval_groups_on_approval_group; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_user_approval_groups_on_approval_group ON public.user_approval_groups USING btree (approval_group);


--
-- Name: index_user_approval_groups_on_user_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_user_approval_groups_on_user_id ON public.user_approval_groups USING btree (user_id);


--
-- Name: index_user_approval_groups_on_user_id_and_approval_group; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX index_user_approval_groups_on_user_id_and_approval_group ON public.user_approval_groups USING btree (user_id, approval_group);


--
-- Name: index_user_time_categories_on_time_category_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_user_time_categories_on_time_category_id ON public.user_time_categories USING btree (time_category_id);


--
-- Name: index_user_time_categories_on_user_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_user_time_categories_on_user_id ON public.user_time_categories USING btree (user_id);


--
-- Name: index_user_time_categories_on_user_id_and_time_category_id; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX index_user_time_categories_on_user_id_and_time_category_id ON public.user_time_categories USING btree (user_id, time_category_id);


--
-- Name: index_users_on_approval_group; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_users_on_approval_group ON public.users USING btree (approval_group);


--
-- Name: index_users_on_clerk_id; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX index_users_on_clerk_id ON public.users USING btree (clerk_id);


--
-- Name: index_users_on_email; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_users_on_email ON public.users USING btree (email);


--
-- Name: index_users_on_is_active; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_users_on_is_active ON public.users USING btree (is_active);


--
-- Name: index_users_on_is_intern; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_users_on_is_intern ON public.users USING btree (is_intern);


--
-- Name: index_users_on_kiosk_enabled; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_users_on_kiosk_enabled ON public.users USING btree (kiosk_enabled);


--
-- Name: index_users_on_kiosk_locked_until; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_users_on_kiosk_locked_until ON public.users USING btree (kiosk_locked_until);


--
-- Name: index_users_on_kiosk_pin_lookup_hash; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX index_users_on_kiosk_pin_lookup_hash ON public.users USING btree (kiosk_pin_lookup_hash);


--
-- Name: index_users_on_lower_email; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX index_users_on_lower_email ON public.users USING btree (lower((email)::text)) WHERE ((email IS NOT NULL) AND (btrim((email)::text) <> ''::text));


--
-- Name: index_users_on_payroll_integration_uuid; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX index_users_on_payroll_integration_uuid ON public.users USING btree (payroll_integration_uuid);


--
-- Name: index_users_on_personal_access_enabled; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_users_on_personal_access_enabled ON public.users USING btree (personal_access_enabled);


--
-- Name: index_users_on_public_team_visibility_and_sort; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_users_on_public_team_visibility_and_sort ON public.users USING btree (public_team_enabled, public_team_sort_order);


--
-- Name: index_users_on_role; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_users_on_role ON public.users USING btree (role);


--
-- Name: index_users_on_terminated_by_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_users_on_terminated_by_id ON public.users USING btree (terminated_by_id);


--
-- Name: index_users_on_time_tracking_enabled; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_users_on_time_tracking_enabled ON public.users USING btree (time_tracking_enabled);


--
-- Name: audit_logs audit_logs_append_only; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER audit_logs_append_only BEFORE DELETE OR UPDATE ON public.audit_logs FOR EACH ROW EXECUTE FUNCTION public.protect_audit_logs_from_mutation();


--
-- Name: payroll_manual_allocations capture_payroll_manual_allocation_revision; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER capture_payroll_manual_allocation_revision AFTER INSERT OR UPDATE ON public.payroll_manual_allocations FOR EACH ROW EXECUTE FUNCTION public.capture_payroll_manual_allocation_revision();


--
-- Name: payroll_batch_entries payroll_batch_entries_append_only; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER payroll_batch_entries_append_only BEFORE DELETE OR UPDATE ON public.payroll_batch_entries FOR EACH ROW EXECUTE FUNCTION public.protect_finalized_payroll_records();


--
-- Name: payroll_batch_exclusions payroll_batch_exclusions_append_only; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER payroll_batch_exclusions_append_only BEFORE DELETE OR UPDATE ON public.payroll_batch_exclusions FOR EACH ROW EXECUTE FUNCTION public.protect_finalized_payroll_records();


--
-- Name: payroll_batch_processing_events payroll_batch_processing_events_append_only; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER payroll_batch_processing_events_append_only BEFORE DELETE OR UPDATE ON public.payroll_batch_processing_events FOR EACH ROW EXECUTE FUNCTION public.protect_finalized_payroll_records();


--
-- Name: payroll_batch_processing_events payroll_batch_processing_events_live_batch; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER payroll_batch_processing_events_live_batch BEFORE INSERT ON public.payroll_batch_processing_events FOR EACH ROW EXECUTE FUNCTION public.refuse_superseded_payroll_batch_receipt();


--
-- Name: payroll_batch_supersessions payroll_batch_supersessions_append_only; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER payroll_batch_supersessions_append_only BEFORE DELETE OR UPDATE ON public.payroll_batch_supersessions FOR EACH ROW EXECUTE FUNCTION public.protect_finalized_payroll_records();


--
-- Name: payroll_batch_supersessions payroll_batch_supersessions_limit; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER payroll_batch_supersessions_limit BEFORE INSERT ON public.payroll_batch_supersessions FOR EACH ROW EXECUTE FUNCTION public.limit_payroll_batch_supersessions_per_period();


--
-- Name: payroll_batch_supersessions payroll_batch_supersessions_prevent_truncate; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER payroll_batch_supersessions_prevent_truncate BEFORE TRUNCATE ON public.payroll_batch_supersessions FOR EACH STATEMENT EXECUTE FUNCTION public.protect_finalized_payroll_records();


--
-- Name: payroll_batches payroll_batches_append_only; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER payroll_batches_append_only BEFORE DELETE OR UPDATE ON public.payroll_batches FOR EACH ROW EXECUTE FUNCTION public.protect_finalized_payroll_records();


--
-- Name: payroll_batches payroll_batches_reopen_generation; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER payroll_batches_reopen_generation BEFORE INSERT ON public.payroll_batches FOR EACH ROW EXECUTE FUNCTION public.require_payroll_batch_reopen_generation();


--
-- Name: payroll_calendar_periods payroll_calendar_lock_mode_immutable; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER payroll_calendar_lock_mode_immutable BEFORE UPDATE ON public.payroll_calendar_periods FOR EACH ROW EXECUTE FUNCTION public.protect_payroll_calendar_lock_mode();


--
-- Name: payroll_calendar_periods payroll_calendar_manual_finalization_guard; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER payroll_calendar_manual_finalization_guard BEFORE INSERT OR UPDATE ON public.payroll_calendar_periods FOR EACH ROW EXECUTE FUNCTION public.require_audited_manual_calendar_lock();


--
-- Name: payroll_calendar_period_revisions payroll_calendar_period_revisions_append_only; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER payroll_calendar_period_revisions_append_only BEFORE DELETE OR UPDATE ON public.payroll_calendar_period_revisions FOR EACH ROW EXECUTE FUNCTION public.protect_payroll_calendar_revision();


--
-- Name: payroll_calendar_periods payroll_calendar_periods_cutoff_guard; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER payroll_calendar_periods_cutoff_guard BEFORE DELETE OR UPDATE ON public.payroll_calendar_periods FOR EACH ROW EXECUTE FUNCTION public.protect_payroll_calendar_period_after_cutoff();


--
-- Name: payroll_entry_processing_events payroll_entry_processing_events_append_only; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER payroll_entry_processing_events_append_only BEFORE DELETE OR UPDATE ON public.payroll_entry_processing_events FOR EACH ROW EXECUTE FUNCTION public.protect_finalized_payroll_records();


--
-- Name: payroll_entry_processing_events payroll_entry_processing_events_live_batch; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER payroll_entry_processing_events_live_batch BEFORE INSERT ON public.payroll_entry_processing_events FOR EACH ROW EXECUTE FUNCTION public.refuse_superseded_payroll_batch_receipt();


--
-- Name: payroll_integration_commands payroll_integration_commands_append_only; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER payroll_integration_commands_append_only BEFORE DELETE OR UPDATE ON public.payroll_integration_commands FOR EACH ROW EXECUTE FUNCTION public.protect_payroll_integration_command();


--
-- Name: payroll_integration_commands payroll_integration_commands_prevent_truncate; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER payroll_integration_commands_prevent_truncate BEFORE TRUNCATE ON public.payroll_integration_commands FOR EACH STATEMENT EXECUTE FUNCTION public.protect_payroll_integration_command();


--
-- Name: payroll_late_hours_retirements payroll_late_hours_retirements_append_only; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER payroll_late_hours_retirements_append_only BEFORE DELETE OR UPDATE ON public.payroll_late_hours_retirements FOR EACH ROW EXECUTE FUNCTION public.protect_finalized_payroll_records();


--
-- Name: payroll_late_hours_retirements payroll_late_hours_retirements_prevent_truncate; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER payroll_late_hours_retirements_prevent_truncate BEFORE TRUNCATE ON public.payroll_late_hours_retirements FOR EACH STATEMENT EXECUTE FUNCTION public.protect_finalized_payroll_records();


--
-- Name: payroll_lock_rollouts payroll_lock_rollouts_immutable; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER payroll_lock_rollouts_immutable BEFORE DELETE OR UPDATE ON public.payroll_lock_rollouts FOR EACH ROW EXECUTE FUNCTION public.protect_payroll_lock_rollout();


--
-- Name: payroll_lock_rollouts payroll_lock_rollouts_prevent_truncate; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER payroll_lock_rollouts_prevent_truncate BEFORE TRUNCATE ON public.payroll_lock_rollouts FOR EACH STATEMENT EXECUTE FUNCTION public.protect_payroll_lock_rollout();


--
-- Name: payroll_manual_allocation_events payroll_manual_allocation_events_append_only; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER payroll_manual_allocation_events_append_only BEFORE DELETE OR UPDATE ON public.payroll_manual_allocation_events FOR EACH ROW EXECUTE FUNCTION public.protect_finalized_payroll_records();


--
-- Name: payroll_manual_allocation_events payroll_manual_allocation_events_prevent_truncate; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER payroll_manual_allocation_events_prevent_truncate BEFORE TRUNCATE ON public.payroll_manual_allocation_events FOR EACH STATEMENT EXECUTE FUNCTION public.protect_finalized_payroll_records();


--
-- Name: payroll_manual_allocation_revisions payroll_manual_allocation_revisions_append_only; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER payroll_manual_allocation_revisions_append_only BEFORE DELETE OR UPDATE ON public.payroll_manual_allocation_revisions FOR EACH ROW EXECUTE FUNCTION public.protect_finalized_payroll_records();


--
-- Name: payroll_manual_allocation_revisions payroll_manual_allocation_revisions_prevent_truncate; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER payroll_manual_allocation_revisions_prevent_truncate BEFORE TRUNCATE ON public.payroll_manual_allocation_revisions FOR EACH STATEMENT EXECUTE FUNCTION public.protect_finalized_payroll_records();


--
-- Name: payroll_manual_allocations payroll_manual_allocations_prevent_delete; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER payroll_manual_allocations_prevent_delete BEFORE DELETE ON public.payroll_manual_allocations FOR EACH ROW EXECUTE FUNCTION public.protect_finalized_payroll_records();


--
-- Name: payroll_manual_allocations payroll_manual_allocations_prevent_truncate; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER payroll_manual_allocations_prevent_truncate BEFORE TRUNCATE ON public.payroll_manual_allocations FOR EACH STATEMENT EXECUTE FUNCTION public.protect_finalized_payroll_records();


--
-- Name: payroll_obligation_corrections payroll_obligation_corrections_append_only; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER payroll_obligation_corrections_append_only BEFORE DELETE OR UPDATE ON public.payroll_obligation_corrections FOR EACH ROW EXECUTE FUNCTION public.protect_finalized_payroll_records();


--
-- Name: payroll_obligation_corrections payroll_obligation_corrections_prevent_truncate; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER payroll_obligation_corrections_prevent_truncate BEFORE TRUNCATE ON public.payroll_obligation_corrections FOR EACH STATEMENT EXECUTE FUNCTION public.protect_finalized_payroll_records();


--
-- Name: payroll_outbox_events payroll_outbox_events_payload_immutable; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER payroll_outbox_events_payload_immutable BEFORE DELETE OR UPDATE ON public.payroll_outbox_events FOR EACH ROW EXECUTE FUNCTION public.protect_payroll_outbox_payload();


--
-- Name: payroll_payment_attestation_events payroll_payment_attestation_events_append_only; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER payroll_payment_attestation_events_append_only BEFORE DELETE OR UPDATE ON public.payroll_payment_attestation_events FOR EACH ROW EXECUTE FUNCTION public.protect_finalized_payroll_records();


--
-- Name: payroll_payment_attestation_events payroll_payment_attestation_events_prevent_truncate; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER payroll_payment_attestation_events_prevent_truncate BEFORE TRUNCATE ON public.payroll_payment_attestation_events FOR EACH STATEMENT EXECUTE FUNCTION public.protect_finalized_payroll_records();


--
-- Name: payroll_payment_attestations payroll_payment_attestation_history_immutable; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER payroll_payment_attestation_history_immutable BEFORE DELETE OR UPDATE ON public.payroll_payment_attestations FOR EACH ROW EXECUTE FUNCTION public.protect_payroll_payment_attestation_history();


--
-- Name: payroll_payment_attestations payroll_payment_attestation_history_prevent_truncate; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER payroll_payment_attestation_history_prevent_truncate BEFORE TRUNCATE ON public.payroll_payment_attestations FOR EACH STATEMENT EXECUTE FUNCTION public.protect_payroll_payment_attestation_history();


--
-- Name: payroll_period_ownership_fence_events payroll_period_ownership_fence_events_append_only; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER payroll_period_ownership_fence_events_append_only BEFORE DELETE OR UPDATE ON public.payroll_period_ownership_fence_events FOR EACH ROW EXECUTE FUNCTION public.protect_payroll_period_ownership_fence_events();


--
-- Name: payroll_period_ownership_fence_events payroll_period_ownership_fence_events_no_truncate; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER payroll_period_ownership_fence_events_no_truncate BEFORE TRUNCATE ON public.payroll_period_ownership_fence_events FOR EACH STATEMENT EXECUTE FUNCTION public.protect_payroll_period_ownership_fence_events();


--
-- Name: payroll_period_ownership_fences payroll_period_ownership_fences_lifecycle; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER payroll_period_ownership_fences_lifecycle BEFORE DELETE OR UPDATE ON public.payroll_period_ownership_fences FOR EACH ROW EXECUTE FUNCTION public.protect_payroll_period_ownership_fences();


--
-- Name: payroll_period_ownership_fences payroll_period_ownership_fences_no_truncate; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER payroll_period_ownership_fences_no_truncate BEFORE TRUNCATE ON public.payroll_period_ownership_fences FOR EACH STATEMENT EXECUTE FUNCTION public.protect_payroll_period_ownership_fences();


--
-- Name: payroll_settlement_case_events payroll_settlement_case_events_append_only; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER payroll_settlement_case_events_append_only BEFORE DELETE OR UPDATE ON public.payroll_settlement_case_events FOR EACH ROW EXECUTE FUNCTION public.protect_finalized_payroll_records();


--
-- Name: payroll_settlement_case_events payroll_settlement_case_events_prevent_truncate; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER payroll_settlement_case_events_prevent_truncate BEFORE TRUNCATE ON public.payroll_settlement_case_events FOR EACH STATEMENT EXECUTE FUNCTION public.protect_finalized_payroll_records();


--
-- Name: payroll_settlement_cases payroll_settlement_cases_live_origin; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER payroll_settlement_cases_live_origin BEFORE INSERT ON public.payroll_settlement_cases FOR EACH ROW EXECUTE FUNCTION public.refuse_superseded_settlement_case_origin();


--
-- Name: payroll_time_entry_revisions payroll_time_entry_revisions_append_only; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER payroll_time_entry_revisions_append_only BEFORE DELETE OR UPDATE ON public.payroll_time_entry_revisions FOR EACH ROW EXECUTE FUNCTION public.protect_finalized_payroll_records();


--
-- Name: payroll_time_entry_revisions payroll_time_entry_revisions_prevent_truncate; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER payroll_time_entry_revisions_prevent_truncate BEFORE TRUNCATE ON public.payroll_time_entry_revisions FOR EACH STATEMENT EXECUTE FUNCTION public.protect_finalized_payroll_records();


--
-- Name: time_entries time_entries_capture_payroll_revision; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER time_entries_capture_payroll_revision AFTER INSERT OR DELETE OR UPDATE ON public.time_entries FOR EACH ROW EXECUTE FUNCTION public.capture_payroll_time_entry_revision();


--
-- Name: time_entry_breaks time_entry_breaks_capture_payroll_revision; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER time_entry_breaks_capture_payroll_revision AFTER INSERT OR DELETE OR UPDATE ON public.time_entry_breaks FOR EACH ROW EXECUTE FUNCTION public.capture_payroll_break_revision();


--
-- Name: payroll_manual_allocations fk_manual_allocations_time_category; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_manual_allocations
    ADD CONSTRAINT fk_manual_allocations_time_category FOREIGN KEY (time_category_id) REFERENCES public.time_categories(id);


--
-- Name: payroll_cutoff_acknowledgements fk_rails_024d4304d6; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_cutoff_acknowledgements
    ADD CONSTRAINT fk_rails_024d4304d6 FOREIGN KEY (user_id) REFERENCES public.users(id);


--
-- Name: payroll_late_hours_retirements fk_rails_047a230159; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_late_hours_retirements
    ADD CONSTRAINT fk_rails_047a230159 FOREIGN KEY (payroll_batch_id) REFERENCES public.payroll_batches(id);


--
-- Name: payroll_manual_allocations fk_rails_086e3c35c2; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_manual_allocations
    ADD CONSTRAINT fk_rails_086e3c35c2 FOREIGN KEY (user_id) REFERENCES public.users(id);


--
-- Name: payroll_payment_attestations fk_rails_09f9465d79; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_payment_attestations
    ADD CONSTRAINT fk_rails_09f9465d79 FOREIGN KEY (retracted_by_id) REFERENCES public.users(id);


--
-- Name: payroll_obligation_corrections fk_rails_1080e33d60; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_obligation_corrections
    ADD CONSTRAINT fk_rails_1080e33d60 FOREIGN KEY (payroll_batch_entry_id) REFERENCES public.payroll_batch_entries(id);


--
-- Name: payroll_batch_supersessions fk_rails_1a492784a9; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_batch_supersessions
    ADD CONSTRAINT fk_rails_1a492784a9 FOREIGN KEY (payroll_batch_id) REFERENCES public.payroll_batches(id);


--
-- Name: time_entries fk_rails_1a91ee6a57; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.time_entries
    ADD CONSTRAINT fk_rails_1a91ee6a57 FOREIGN KEY (time_category_id) REFERENCES public.time_categories(id);


--
-- Name: audit_logs fk_rails_1f26bc34ae; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.audit_logs
    ADD CONSTRAINT fk_rails_1f26bc34ae FOREIGN KEY (user_id) REFERENCES public.users(id);


--
-- Name: payroll_batch_processing_events fk_rails_2065ea9686; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_batch_processing_events
    ADD CONSTRAINT fk_rails_2065ea9686 FOREIGN KEY (payroll_batch_id) REFERENCES public.payroll_batches(id) ON DELETE CASCADE;


--
-- Name: payroll_payment_attestations fk_rails_211ae83d74; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_payment_attestations
    ADD CONSTRAINT fk_rails_211ae83d74 FOREIGN KEY (recorded_by_id) REFERENCES public.users(id);


--
-- Name: user_approval_groups fk_rails_29637a3180; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.user_approval_groups
    ADD CONSTRAINT fk_rails_29637a3180 FOREIGN KEY (user_id) REFERENCES public.users(id);


--
-- Name: payroll_period_ownership_fences fk_rails_2aecee049e; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_period_ownership_fences
    ADD CONSTRAINT fk_rails_2aecee049e FOREIGN KEY (updated_by_user_id) REFERENCES public.users(id) ON DELETE RESTRICT;


--
-- Name: payroll_batch_entries fk_rails_2daa69183f; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_batch_entries
    ADD CONSTRAINT fk_rails_2daa69183f FOREIGN KEY (payroll_batch_id) REFERENCES public.payroll_batches(id) ON DELETE CASCADE;


--
-- Name: employee_pay_rates fk_rails_31663a1dca; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.employee_pay_rates
    ADD CONSTRAINT fk_rails_31663a1dca FOREIGN KEY (time_category_id) REFERENCES public.time_categories(id);


--
-- Name: solid_queue_recurring_executions fk_rails_318a5533ed; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.solid_queue_recurring_executions
    ADD CONSTRAINT fk_rails_318a5533ed FOREIGN KEY (job_id) REFERENCES public.solid_queue_jobs(id) ON DELETE CASCADE;


--
-- Name: payroll_settlement_reconciliations fk_rails_31d292553b; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_settlement_reconciliations
    ADD CONSTRAINT fk_rails_31d292553b FOREIGN KEY (payroll_calendar_period_id) REFERENCES public.payroll_calendar_periods(id) ON DELETE RESTRICT;


--
-- Name: payroll_account_link_sessions fk_rails_335464c4c1; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_account_link_sessions
    ADD CONSTRAINT fk_rails_335464c4c1 FOREIGN KEY (linked_user_id) REFERENCES public.users(id) ON DELETE SET NULL;


--
-- Name: solid_queue_failed_executions fk_rails_39bbc7a631; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.solid_queue_failed_executions
    ADD CONSTRAINT fk_rails_39bbc7a631 FOREIGN KEY (job_id) REFERENCES public.solid_queue_jobs(id) ON DELETE CASCADE;


--
-- Name: pay_document_downloads fk_rails_39f584bc6d; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.pay_document_downloads
    ADD CONSTRAINT fk_rails_39f584bc6d FOREIGN KEY (pay_document_item_id) REFERENCES public.pay_document_items(id);


--
-- Name: time_entries fk_rails_3afcdd7800; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.time_entries
    ADD CONSTRAINT fk_rails_3afcdd7800 FOREIGN KEY (approved_by_id) REFERENCES public.users(id);


--
-- Name: payroll_manual_allocations fk_rails_3b16dab34b; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_manual_allocations
    ADD CONSTRAINT fk_rails_3b16dab34b FOREIGN KEY (time_entry_id) REFERENCES public.time_entries(id);


--
-- Name: schedules fk_rails_3c900465fa; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.schedules
    ADD CONSTRAINT fk_rails_3c900465fa FOREIGN KEY (user_id) REFERENCES public.users(id);


--
-- Name: pay_document_deliveries fk_rails_3daff30c02; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.pay_document_deliveries
    ADD CONSTRAINT fk_rails_3daff30c02 FOREIGN KEY (sent_by_id) REFERENCES public.users(id);


--
-- Name: payroll_outbox_events fk_rails_3ef98dfa9e; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_outbox_events
    ADD CONSTRAINT fk_rails_3ef98dfa9e FOREIGN KEY (payroll_calendar_period_id) REFERENCES public.payroll_calendar_periods(id) ON DELETE RESTRICT;


--
-- Name: employee_pay_rates fk_rails_3f5ac92d21; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.employee_pay_rates
    ADD CONSTRAINT fk_rails_3f5ac92d21 FOREIGN KEY (user_id) REFERENCES public.users(id);


--
-- Name: payroll_late_hours_retirements fk_rails_40be8aba10; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_late_hours_retirements
    ADD CONSTRAINT fk_rails_40be8aba10 FOREIGN KEY (origin_payroll_calendar_period_id) REFERENCES public.payroll_calendar_periods(id);


--
-- Name: leave_requests fk_rails_4268444d33; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.leave_requests
    ADD CONSTRAINT fk_rails_4268444d33 FOREIGN KEY (cancelled_by_id) REFERENCES public.users(id);


--
-- Name: payroll_cutoff_acknowledgements fk_rails_483355d7fe; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_cutoff_acknowledgements
    ADD CONSTRAINT fk_rails_483355d7fe FOREIGN KEY (payroll_calendar_period_id) REFERENCES public.payroll_calendar_periods(id);


--
-- Name: time_entry_breaks fk_rails_4cb8cc8496; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.time_entry_breaks
    ADD CONSTRAINT fk_rails_4cb8cc8496 FOREIGN KEY (time_entry_id) REFERENCES public.time_entries(id);


--
-- Name: solid_queue_blocked_executions fk_rails_4cd34e2228; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.solid_queue_blocked_executions
    ADD CONSTRAINT fk_rails_4cd34e2228 FOREIGN KEY (job_id) REFERENCES public.solid_queue_jobs(id) ON DELETE CASCADE;


--
-- Name: user_time_categories fk_rails_51807b7664; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.user_time_categories
    ADD CONSTRAINT fk_rails_51807b7664 FOREIGN KEY (time_category_id) REFERENCES public.time_categories(id);


--
-- Name: payroll_payment_attestations fk_rails_53d42b7a54; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_payment_attestations
    ADD CONSTRAINT fk_rails_53d42b7a54 FOREIGN KEY (user_id) REFERENCES public.users(id);


--
-- Name: payroll_period_ownership_fence_events fk_rails_559bc4a30d; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_period_ownership_fence_events
    ADD CONSTRAINT fk_rails_559bc4a30d FOREIGN KEY (fence_id) REFERENCES public.payroll_period_ownership_fences(id) ON DELETE RESTRICT;


--
-- Name: time_entries fk_rails_5a62b64f2d; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.time_entries
    ADD CONSTRAINT fk_rails_5a62b64f2d FOREIGN KEY (overtime_approved_by_id) REFERENCES public.users(id);


--
-- Name: payroll_settlement_cases fk_rails_5fcbd37628; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_settlement_cases
    ADD CONSTRAINT fk_rails_5fcbd37628 FOREIGN KEY (origin_payroll_batch_id) REFERENCES public.payroll_batches(id) ON DELETE RESTRICT;


--
-- Name: payroll_batches fk_rails_634c1f225c; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_batches
    ADD CONSTRAINT fk_rails_634c1f225c FOREIGN KEY (finalized_by_id) REFERENCES public.users(id) ON DELETE SET NULL;


--
-- Name: payroll_settlement_cases fk_rails_63b2b1283f; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_settlement_cases
    ADD CONSTRAINT fk_rails_63b2b1283f FOREIGN KEY (origin_payroll_batch_exclusion_id) REFERENCES public.payroll_batch_exclusions(id) ON DELETE RESTRICT;


--
-- Name: payroll_integration_grants fk_rails_6cad167610; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_integration_grants
    ADD CONSTRAINT fk_rails_6cad167610 FOREIGN KEY (user_id) REFERENCES public.users(id) ON DELETE CASCADE;


--
-- Name: payroll_account_links fk_rails_6f62c05926; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_account_links
    ADD CONSTRAINT fk_rails_6f62c05926 FOREIGN KEY (user_id) REFERENCES public.users(id) ON DELETE RESTRICT;


--
-- Name: payroll_obligation_corrections fk_rails_769d376d69; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_obligation_corrections
    ADD CONSTRAINT fk_rails_769d376d69 FOREIGN KEY (predecessor_event_id) REFERENCES public.payroll_entry_processing_events(id);


--
-- Name: payroll_calendar_periods fk_rails_76b188599e; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_calendar_periods
    ADD CONSTRAINT fk_rails_76b188599e FOREIGN KEY (payroll_batch_id) REFERENCES public.payroll_batches(id) ON DELETE RESTRICT;


--
-- Name: payroll_manual_allocations fk_rails_7c0a9e324c; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_manual_allocations
    ADD CONSTRAINT fk_rails_7c0a9e324c FOREIGN KEY (recorded_by_id) REFERENCES public.users(id);


--
-- Name: pay_document_requests fk_rails_7e7d105dfd; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.pay_document_requests
    ADD CONSTRAINT fk_rails_7e7d105dfd FOREIGN KEY (resolved_by_id) REFERENCES public.users(id);


--
-- Name: payroll_settlement_cases fk_rails_80fb0295f2; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_settlement_cases
    ADD CONSTRAINT fk_rails_80fb0295f2 FOREIGN KEY (included_payroll_batch_id) REFERENCES public.payroll_batches(id) ON DELETE RESTRICT;


--
-- Name: solid_queue_ready_executions fk_rails_81fcbd66af; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.solid_queue_ready_executions
    ADD CONSTRAINT fk_rails_81fcbd66af FOREIGN KEY (job_id) REFERENCES public.solid_queue_jobs(id) ON DELETE CASCADE;


--
-- Name: pay_document_deliveries fk_rails_8530761cdd; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.pay_document_deliveries
    ADD CONSTRAINT fk_rails_8530761cdd FOREIGN KEY (user_id) REFERENCES public.users(id);


--
-- Name: payroll_payment_attestations fk_rails_8cb89e210c; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_payment_attestations
    ADD CONSTRAINT fk_rails_8cb89e210c FOREIGN KEY (resolved_manual_allocation_id) REFERENCES public.payroll_manual_allocations(id);


--
-- Name: pay_document_deliveries fk_rails_8cdb042341; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.pay_document_deliveries
    ADD CONSTRAINT fk_rails_8cdb042341 FOREIGN KEY (revoked_by_id) REFERENCES public.users(id);


--
-- Name: payroll_settlement_cases fk_rails_8fd3fba472; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_settlement_cases
    ADD CONSTRAINT fk_rails_8fd3fba472 FOREIGN KEY (assigned_to_id) REFERENCES public.users(id) ON DELETE SET NULL;


--
-- Name: payroll_entry_processing_events fk_rails_94a8c847a2; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_entry_processing_events
    ADD CONSTRAINT fk_rails_94a8c847a2 FOREIGN KEY (payroll_batch_id) REFERENCES public.payroll_batches(id) ON DELETE CASCADE;


--
-- Name: pay_document_downloads fk_rails_961ecb4075; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.pay_document_downloads
    ADD CONSTRAINT fk_rails_961ecb4075 FOREIGN KEY (pay_document_delivery_id) REFERENCES public.pay_document_deliveries(id);


--
-- Name: payroll_settlement_case_events fk_rails_98f55c85d5; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_settlement_case_events
    ADD CONSTRAINT fk_rails_98f55c85d5 FOREIGN KEY (actor_id) REFERENCES public.users(id) ON DELETE RESTRICT;


--
-- Name: active_storage_variant_records fk_rails_993965df05; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.active_storage_variant_records
    ADD CONSTRAINT fk_rails_993965df05 FOREIGN KEY (blob_id) REFERENCES public.active_storage_blobs(id);


--
-- Name: leave_requests fk_rails_996ad01a40; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.leave_requests
    ADD CONSTRAINT fk_rails_996ad01a40 FOREIGN KEY (reviewed_by_id) REFERENCES public.users(id);


--
-- Name: solid_queue_claimed_executions fk_rails_9cfe4d4944; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.solid_queue_claimed_executions
    ADD CONSTRAINT fk_rails_9cfe4d4944 FOREIGN KEY (job_id) REFERENCES public.solid_queue_jobs(id) ON DELETE CASCADE;


--
-- Name: review_batch_items fk_rails_a26e47ee9c; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.review_batch_items
    ADD CONSTRAINT fk_rails_a26e47ee9c FOREIGN KEY (review_batch_id) REFERENCES public.review_batches(id);


--
-- Name: payroll_payment_attestation_events fk_rails_a48631bea5; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_payment_attestation_events
    ADD CONSTRAINT fk_rails_a48631bea5 FOREIGN KEY (actor_id) REFERENCES public.users(id);


--
-- Name: payroll_settlement_cases fk_rails_a72c455e9b; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_settlement_cases
    ADD CONSTRAINT fk_rails_a72c455e9b FOREIGN KEY (supersedes_case_id) REFERENCES public.payroll_settlement_cases(id) ON DELETE RESTRICT;


--
-- Name: user_time_categories fk_rails_ad936d8258; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.user_time_categories
    ADD CONSTRAINT fk_rails_ad936d8258 FOREIGN KEY (user_id) REFERENCES public.users(id);


--
-- Name: leave_requests fk_rails_ae3b26a732; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.leave_requests
    ADD CONSTRAINT fk_rails_ae3b26a732 FOREIGN KEY (user_id) REFERENCES public.users(id);


--
-- Name: payroll_settlement_case_events fk_rails_aee89cc6b6; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_settlement_case_events
    ADD CONSTRAINT fk_rails_aee89cc6b6 FOREIGN KEY (payroll_settlement_case_id) REFERENCES public.payroll_settlement_cases(id) ON DELETE RESTRICT;


--
-- Name: payroll_payment_attestations fk_rails_b2516ff337; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_payment_attestations
    ADD CONSTRAINT fk_rails_b2516ff337 FOREIGN KEY (time_entry_id) REFERENCES public.time_entries(id);


--
-- Name: payroll_payment_attestations fk_rails_b38fb86eba; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_payment_attestations
    ADD CONSTRAINT fk_rails_b38fb86eba FOREIGN KEY (resolved_issued_event_id) REFERENCES public.payroll_manual_allocation_events(id);


--
-- Name: time_entries fk_rails_b471d1824b; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.time_entries
    ADD CONSTRAINT fk_rails_b471d1824b FOREIGN KEY (user_id) REFERENCES public.users(id);


--
-- Name: payroll_late_hours_retirements fk_rails_b755b58b05; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_late_hours_retirements
    ADD CONSTRAINT fk_rails_b755b58b05 FOREIGN KEY (actor_id) REFERENCES public.users(id);


--
-- Name: users fk_rails_bb6c1cdd53; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.users
    ADD CONSTRAINT fk_rails_bb6c1cdd53 FOREIGN KEY (terminated_by_id) REFERENCES public.users(id) ON DELETE SET NULL;


--
-- Name: payroll_manual_allocation_events fk_rails_bde813144c; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_manual_allocation_events
    ADD CONSTRAINT fk_rails_bde813144c FOREIGN KEY (payroll_manual_allocation_id) REFERENCES public.payroll_manual_allocations(id);


--
-- Name: site_media fk_rails_bf8870d145; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.site_media
    ADD CONSTRAINT fk_rails_bf8870d145 FOREIGN KEY (uploaded_by_id) REFERENCES public.users(id);


--
-- Name: pay_document_requests fk_rails_c11acedd95; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.pay_document_requests
    ADD CONSTRAINT fk_rails_c11acedd95 FOREIGN KEY (user_id) REFERENCES public.users(id);


--
-- Name: pay_document_deliveries fk_rails_c1f66c2cec; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.pay_document_deliveries
    ADD CONSTRAINT fk_rails_c1f66c2cec FOREIGN KEY (pay_document_request_id) REFERENCES public.pay_document_requests(id);


--
-- Name: active_storage_attachments fk_rails_c3b3935057; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.active_storage_attachments
    ADD CONSTRAINT fk_rails_c3b3935057 FOREIGN KEY (blob_id) REFERENCES public.active_storage_blobs(id);


--
-- Name: solid_queue_scheduled_executions fk_rails_c4316f352d; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.solid_queue_scheduled_executions
    ADD CONSTRAINT fk_rails_c4316f352d FOREIGN KEY (job_id) REFERENCES public.solid_queue_jobs(id) ON DELETE CASCADE;


--
-- Name: report_exports fk_rails_c507e69606; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.report_exports
    ADD CONSTRAINT fk_rails_c507e69606 FOREIGN KEY (generated_by_id) REFERENCES public.users(id);


--
-- Name: payroll_payment_attestations fk_rails_ca41af86bb; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_payment_attestations
    ADD CONSTRAINT fk_rails_ca41af86bb FOREIGN KEY (resolved_by_id) REFERENCES public.users(id);


--
-- Name: payroll_batch_exclusions fk_rails_ce85143575; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_batch_exclusions
    ADD CONSTRAINT fk_rails_ce85143575 FOREIGN KEY (payroll_batch_id) REFERENCES public.payroll_batches(id) ON DELETE CASCADE;


--
-- Name: payroll_calendar_period_revisions fk_rails_d376da3b87; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_calendar_period_revisions
    ADD CONSTRAINT fk_rails_d376da3b87 FOREIGN KEY (payroll_calendar_period_id) REFERENCES public.payroll_calendar_periods(id) ON DELETE RESTRICT;


--
-- Name: pay_document_items fk_rails_d45aaacbf9; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.pay_document_items
    ADD CONSTRAINT fk_rails_d45aaacbf9 FOREIGN KEY (pay_document_delivery_id) REFERENCES public.pay_document_deliveries(id);


--
-- Name: time_entries fk_rails_e358f238b8; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.time_entries
    ADD CONSTRAINT fk_rails_e358f238b8 FOREIGN KEY (schedule_id) REFERENCES public.schedules(id);


--
-- Name: schedules fk_rails_e5a6d0fc5e; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.schedules
    ADD CONSTRAINT fk_rails_e5a6d0fc5e FOREIGN KEY (created_by_id) REFERENCES public.users(id);


--
-- Name: payroll_payment_attestation_events fk_rails_e81c621c98; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_payment_attestation_events
    ADD CONSTRAINT fk_rails_e81c621c98 FOREIGN KEY (payroll_payment_attestation_id) REFERENCES public.payroll_payment_attestations(id);


--
-- Name: payroll_batch_supersessions fk_rails_f1c1110ab2; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_batch_supersessions
    ADD CONSTRAINT fk_rails_f1c1110ab2 FOREIGN KEY (payroll_calendar_period_id) REFERENCES public.payroll_calendar_periods(id);


--
-- Name: payroll_entry_processing_events fk_rails_f227b6eccc; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_entry_processing_events
    ADD CONSTRAINT fk_rails_f227b6eccc FOREIGN KEY (payroll_obligation_correction_id) REFERENCES public.payroll_obligation_corrections(id);


--
-- Name: payroll_manual_allocation_events fk_rails_f249ad28c0; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_manual_allocation_events
    ADD CONSTRAINT fk_rails_f249ad28c0 FOREIGN KEY (actor_id) REFERENCES public.users(id);


--
-- Name: kiosk_device_sessions fk_rails_f6e24c3c85; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.kiosk_device_sessions
    ADD CONSTRAINT fk_rails_f6e24c3c85 FOREIGN KEY (user_id) REFERENCES public.users(id);


--
-- Name: payroll_settlement_cases fk_rails_f9c6b16c38; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_settlement_cases
    ADD CONSTRAINT fk_rails_f9c6b16c38 FOREIGN KEY (target_payroll_calendar_period_id) REFERENCES public.payroll_calendar_periods(id) ON DELETE RESTRICT;


--
-- Name: payroll_period_ownership_fence_events fk_rails_fd88108fee; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_period_ownership_fence_events
    ADD CONSTRAINT fk_rails_fd88108fee FOREIGN KEY (actor_user_id) REFERENCES public.users(id) ON DELETE RESTRICT;


--
-- PostgreSQL database dump complete
--

SET search_path TO "$user", public;

INSERT INTO "schema_migrations" (version) VALUES
('20261222100000'),
('20261208100000'),
('20261115050100'),
('20261115040000'),
('20261115020100'),
('20261115020000'),
('20261115010000'),
('20261114140000'),
('20261114010000'),
('20261111120000'),
('20261111000000'),
('20261110120000'),
('20261110000100'),
('20261110000000'),
('20261102000000'),
('20261025010000'),
('20261024090000'),
('20261024080000'),
('20261024070000'),
('20261024050000'),
('20261024040000'),
('20261024030000'),
('20261024020000'),
('20261024010000'),
('20261013010000'),
('20261011010000'),
('20261007010000'),
('20261003010600'),
('20261003010500'),
('20261003010400'),
('20261003010300'),
('20261003010200'),
('20261003010100'),
('20261001020000'),
('20260930020000'),
('20260930010000'),
('20260929010000'),
('20260922080000'),
('20260915010000'),
('20260914010000'),
('20260913030000'),
('20260913020000'),
('20260913010000'),
('20260904011000'),
('20260904010000'),
('20260902010000'),
('20260831011000'),
('20260831010000'),
('20260830151000'),
('20260830150000'),
('20260829013000'),
('20260829012000'),
('20260829011000'),
('20260829010000'),
('20260817010000'),
('20260617173000'),
('20260611010000'),
('20260527020000'),
('20260527010000'),
('20260507010000'),
('20260430010100'),
('20260430010000'),
('20260428121000'),
('20260427010000'),
('20260424030000'),
('20260423021500'),
('20260423010000'),
('20260409061342'),
('20260404062229'),
('20260404062220'),
('20260402183000'),
('20260402010000'),
('20260331224854'),
('20260331224038'),
('20260331162100'),
('20260331162000'),
('20260330032000'),
('20260324000001'),
('20260322101903'),
('20260322091714'),
('20260320223356'),
('20260320073043'),
('20260320055835'),
('20260320054555'),
('20260320012308'),
('20260319090936'),
('20260319090928'),
('20260319090918'),
('20260318140716'),
('20260318120000'),
('20260318051325'),
('20260318051138'),
('20260228011100'),
('20260228011000'),
('20260228004000'),
('20260228003000'),
('20260228002000'),
('20260227100000'),
('20260226145500'),
('20260226141422'),
('20260208010002'),
('20260208010001'),
('20260208010000'),
('20260131010653'),
('20260131004931'),
('20260131004912'),
('20260131004858'),
('20260131004842'),
('20260127062045'),
('20260127053940'),
('20260125074154'),
('20260125065644'),
('20260124002234'),
('20260120051147'),
('20260119105151'),
('20260119105130'),
('20260119105113'),
('20260119105056'),
('20260119105038'),
('20260119105032'),
('20260119105011'),
('20260119105006'),
('20260119105001'),
('20260119104955'),
('20260119104947'),
('20260119104942');

