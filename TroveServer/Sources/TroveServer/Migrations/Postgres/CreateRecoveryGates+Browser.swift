// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import SQLKit


extension CreateRecoveryGates {
    /// Only the gate writer may attest an incarnation or begin and settle its external write.
    /// Expiry alone cannot establish completion. Retired bindings prevent reuse of a transfer ID.
    static let browserTables: [SQLQueryString] = [
        """
        CREATE TABLE public.recovery_browser_transfers (
            id uuid PRIMARY KEY, environment_id uuid NOT NULL, generation uuid NOT NULL, epoch bigint NOT NULL CHECK (epoch > 0),
            session_key text NOT NULL, principal_id uuid NOT NULL, team_id uuid NOT NULL, study_id uuid NOT NULL,
            export_id uuid NOT NULL, attempt_id uuid NOT NULL, descriptor_digest bytea NOT NULL,
            scopes jsonb NOT NULL, authorized_state text NOT NULL, release_correlation uuid,
            delivery_id uuid UNIQUE, delivery_count bigint, confirmed_bytes bigint NOT NULL DEFAULT 0,
            CHECK ((delivery_id IS NULL) = (delivery_count IS NULL)), CHECK (delivery_count > 0),
            retired boolean NOT NULL DEFAULT false,
            retired_from text, retirement_operation_id uuid REFERENCES public.recovery_operations,
            CHECK (retired = (retired_from IS NOT NULL)),
            FOREIGN KEY (environment_id, generation) REFERENCES public.recovery_environment (environment_id, generation),
            CHECK (NOT retired OR delivery_id IS NULL)
        )
        """,
        "CREATE INDEX recovery_browser_sessions ON public.recovery_browser_transfers (session_key) WHERE NOT retired",
        "CREATE INDEX recovery_browser_delivery ON public.recovery_browser_transfers (study_id) WHERE delivery_id IS NOT NULL"
    ]

    static let browserGuards: [SQLQueryString] = [
        """
        CREATE CONSTRAINT TRIGGER browser_session_commit AFTER INSERT OR UPDATE OR DELETE ON public.browser_export_session_fences
        DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION public.trove_recovery_browser_commit()
        """,
        "ALTER TABLE public.browser_export_session_fences ENABLE ALWAYS TRIGGER browser_session_commit",
        """
        CREATE CONSTRAINT TRIGGER browser_transfer_commit AFTER INSERT OR UPDATE OR DELETE ON public.browser_export_transfers
        DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION public.trove_recovery_browser_commit()
        """,
        "ALTER TABLE public.browser_export_transfers ENABLE ALWAYS TRIGGER browser_transfer_commit"
    ]

    /// The decision and audit follow the native writes. Check their ownership at commit, including on isolated replay.
    static let browserCommit: SQLQueryString = """
        CREATE FUNCTION public.trove_recovery_browser_commit() RETURNS trigger
        LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
        DECLARE
            env public.recovery_environment%ROWTYPE;
            binding text;
            sid uuid;
            ns uuid;
            closed_now boolean;
            closing boolean := false;
            transfer boolean := TG_TABLE_NAME = 'browser_export_transfers';
            affected uuid;
            predecessor text;
        BEGIN
            SELECT * INTO env FROM public.recovery_environment WHERE singleton FOR SHARE NOWAIT;
            IF NOT FOUND AND public.trove_recovery_inactive() THEN RETURN NULL; END IF;
            IF env.singleton IS DISTINCT FROM true OR current_setting('transaction_isolation') <> 'read committed' THEN
                RAISE EXCEPTION 'Browser recovery authority unavailable';
            END IF;
            binding := CASE WHEN TG_OP = 'DELETE' THEN OLD.session_key ELSE NEW.session_key END;
            sid := left(binding, 32)::uuid;
            ns := right(binding, 32)::uuid;
            IF env.active THEN
                PERFORM FROM public.recovery_scopes WHERE scope_kind = 11 AND scope_id = sid AND scope_namespace = ns FOR SHARE NOWAIT;
                IF NOT FOUND THEN RAISE EXCEPTION 'Missing browser recovery scope'; END IF;
            END IF;
            IF TG_OP = 'DELETE' THEN
                IF transfer THEN
                    IF NOT EXISTS (SELECT FROM public.recovery_browser_transfers b WHERE b.id = OLD.id AND b.retired
                        AND b.xmin = pg_current_xact_id()::xid AND b.session_key = binding AND b.delivery_id IS NULL
                        AND b.retired_from = OLD.state AND b.descriptor_digest = sha256(OLD.descriptor)
                        AND b.study_id = OLD.study_id AND b.export_id = OLD.export_id
                        AND (b.environment_id, b.generation) = (env.environment_id, env.generation)) THEN
                        RAISE EXCEPTION 'Browser retirement not authorized';
                    END IF;
                ELSE
                    IF OLD.closed THEN RAISE EXCEPTION 'Browser closure retained'; END IF;
                END IF;
            ELSIF NOT transfer THEN
                IF TG_OP = 'UPDATE' AND OLD.session_key <> NEW.session_key THEN RAISE EXCEPTION 'Browser session changed'; END IF;
                closing := NEW.closed AND (TG_OP = 'INSERT' OR NOT OLD.closed);
            ELSE
                SELECT closed INTO STRICT closed_now FROM public.browser_export_session_fences WHERE session_key = binding FOR SHARE NOWAIT;
                IF TG_OP = 'INSERT' THEN
                    IF NEW.state <> 'awaiting' THEN RAISE EXCEPTION 'Invalid browser grant'; END IF;
                ELSE
                    IF (NEW.id, NEW.session_key, NEW.study_id, NEW.export_id, NEW.issuer, NEW.subject, NEW.client_id, NEW.session_id,
                        NEW.token_expires_at, NEW.capability_hash, NEW.descriptor) IS DISTINCT FROM
                       (OLD.id, OLD.session_key, OLD.study_id, OLD.export_id, OLD.issuer, OLD.subject, OLD.client_id, OLD.session_id,
                        OLD.token_expires_at, OLD.capability_hash, OLD.descriptor) THEN RAISE EXCEPTION 'Browser transfer changed'; END IF;
                    -- An acknowledgement may finish inside a pending fence. Only the private
                    -- dispatch owner can advance the confirmed count in this transaction.
                    IF NEW.bytes_sent IS DISTINCT FROM OLD.bytes_sent THEN
                        IF NOT env.active OR closed_now OR NEW.state <> OLD.state OR NEW.expires_at <> OLD.expires_at
                            OR NEW.bytes_sent <= OLD.bytes_sent OR NOT EXISTS (
                                SELECT FROM public.recovery_browser_transfers b
                                WHERE b.id = NEW.id AND b.session_key = binding AND b.xmin = pg_current_xact_id()::xid
                                    AND b.confirmed_bytes = NEW.bytes_sent AND b.delivery_id IS NULL AND NOT b.retired
                                    AND (b.environment_id, b.generation, b.epoch) = (env.environment_id, env.generation, env.epoch)
                                    AND b.authorized_state = NEW.state AND b.descriptor_digest = sha256(NEW.descriptor)
                            ) THEN RAISE EXCEPTION 'Browser settlement requires its dispatch'; END IF;
                        RETURN NULL;
                    END IF;
                    IF OLD.expires_at <= extract(epoch FROM statement_timestamp()) AND NEW.state NOT IN ('cancelled', 'failed') THEN
                        RAISE EXCEPTION 'Browser transfer expired';
                    END IF;
                    IF NEW.state <> OLD.state AND NOT (
                        (OLD.state = 'awaiting' AND NEW.state = 'streaming') OR (OLD.state = 'streaming' AND NEW.state = 'ready')
                        OR (OLD.state = 'ready' AND NEW.state = 'released')
                        OR (OLD.state IN ('awaiting', 'streaming', 'ready') AND NEW.state IN ('cancelled', 'failed'))
                    ) THEN RAISE EXCEPTION 'Invalid browser transition'; END IF;
                    IF NEW.state = 'released' AND OLD.state = 'ready' AND NOT EXISTS (
                        SELECT FROM public.audit_events a JOIN public.studies s ON s.id = a.study_id AND s.group_id = a.group_id
                        JOIN public.recovery_browser_transfers b ON b.id = NEW.id AND b.release_correlation = a.correlation_id
                        WHERE a.xmin = pg_current_xact_id()::xid AND a.action = 'study.export.disclosure'
                            AND a.outcome = 'disclosure_intent' AND a.target_version = 'browser-download-release'
                            AND a.target_id = NEW.export_id AND a.study_id = NEW.study_id AND a.actor_issuer = NEW.issuer
                            AND a.actor_subject = NEW.subject AND a.executing_client_id = NEW.client_id
                    ) THEN RAISE EXCEPTION 'Missing browser disclosure'; END IF;
                    IF NEW.state = 'cancelled' AND OLD.state <> NEW.state AND closed_now THEN
                        closing := true;
                        affected := OLD.id;
                        predecessor := OLD.state;
                    END IF;
                END IF;
                IF NOT closing AND NOT EXISTS (
                    SELECT FROM public.recovery_browser_transfers b
                    WHERE b.xmin = pg_current_xact_id()::xid AND b.authorized_state = NEW.state AND NOT b.retired
                        AND (b.environment_id, b.generation, b.epoch) = (env.environment_id, env.generation, env.epoch)
                        AND (b.id, b.session_key, b.study_id, b.export_id) = (NEW.id, binding, NEW.study_id, NEW.export_id)
                        AND b.descriptor_digest = sha256(NEW.descriptor)
                        AND b.attempt_id = (convert_from(NEW.descriptor, 'UTF8')::jsonb #>> '{scope,attemptID}')::uuid
                ) THEN RAISE EXCEPTION 'Browser transfer authorization required'; END IF;
                IF NOT closing AND closed_now THEN
                    RAISE EXCEPTION 'Browser session closed';
                END IF;
                IF NOT closing AND EXISTS (
                    SELECT FROM public.studies s JOIN public.recovery_pending p ON p.writing AND (
                        (p.scope_kind = 0 AND p.scope_id = s.group_id) OR (p.scope_kind = 1 AND p.scope_id = s.id)
                    ) WHERE s.id = NEW.study_id
                ) THEN RAISE EXCEPTION 'Browser study fenced'; END IF;
                IF (TG_OP = 'INSERT' OR OLD.state IS DISTINCT FROM NEW.state)
                    AND NOT closing AND NEW.state IN ('awaiting', 'streaming', 'ready', 'released') AND (
                    binding <> encode(sha256(convert_to(
                        octet_length(NEW.issuer)::text || ':' || NEW.issuer || octet_length(NEW.subject)::text || ':' || NEW.subject ||
                        octet_length(NEW.client_id)::text || ':' || NEW.client_id || octet_length(NEW.session_id)::text || ':' || NEW.session_id,
                        'UTF8')), 'hex') OR NOT EXISTS (
                        SELECT FROM public.study_export_jobs j JOIN public.study_export_files f ON f.id = j.id
                        WHERE j.id = NEW.export_id AND j.study_id = NEW.study_id
                            AND convert_from(f.content_descriptor, 'UTF8')::jsonb = convert_from(NEW.descriptor, 'UTF8')::jsonb
                            AND f.attempt_id = (convert_from(NEW.descriptor, 'UTF8')::jsonb #>> '{scope,attemptID}')::uuid
                            AND j.id = (convert_from(NEW.descriptor, 'UTF8')::jsonb #>> '{scope,jobID}')::uuid
                    )
                ) THEN RAISE EXCEPTION 'Invalid browser transfer owner'; END IF;
            END IF;
            IF NOT closing THEN
                IF NOT env.active OR EXISTS (
                    SELECT FROM public.recovery_pending WHERE scope_kind = 11 AND scope_id = sid AND scope_namespace = ns AND writing
                ) THEN RAISE EXCEPTION 'Browser operation fenced'; END IF;
                RETURN NULL;
            END IF;
            IF EXISTS (SELECT FROM public.recovery_browser_transfers WHERE session_key = binding AND delivery_id IS NOT NULL)
                OR EXISTS (SELECT FROM public.browser_export_transfers WHERE session_key = binding AND state IN ('awaiting', 'streaming', 'ready'))
                OR (
                    WITH decisions AS MATERIALIZED (
                        SELECT o.*, convert_from(o.request, 'UTF8')::jsonb AS request_json, convert_from(o.outbox, 'UTF8')::jsonb AS result_json
                        FROM public.recovery_operations o
                        WHERE (o.environment_id, o.generation) = (env.environment_id, env.generation)
                            AND o.xmin = pg_current_xact_id()::xid AND o.winner = o.reservation AND o.outbox IS NOT NULL
                            AND o.attempt_id IS NULL AND o.retired_artifact_id IS NULL
                            AND ((env.active AND o.epoch = env.epoch AND NOT o.sealed AND EXISTS (
                                SELECT FROM public.recovery_pending p WHERE p.operation_id = o.operation_id AND p.writing
                                    AND p.scope_kind = 11 AND p.scope_id = sid AND p.scope_namespace = ns
                            )) OR (NOT env.active AND o.epoch <= env.epoch AND o.sealed))
                    )
                    SELECT count(*) FROM decisions d
                    CROSS JOIN LATERAL (SELECT d.result_json #> '{outcome,browserClosed,_0}' AS effect) r
                    JOIN public.audit_events a ON a.action = 'export.browser.session.closed' AND a.target_id = sid
                        AND a.target_version = encode(sha256(d.request), 'hex') AND a.scope_kind = 'platform' AND a.outcome = 'succeeded'
                    WHERE (d.request_json #>> '{browserSession,id}')::uuid = sid AND (d.request_json #>> '{browserSession,namespace}')::uuid = ns
                        AND (d.request_json->>'principalID')::uuid IS NOT NULL AND jsonb_typeof(d.request_json->'transfers') = 'array'
                        AND d.scopes = jsonb_build_array(jsonb_build_object('browser_session', d.request_json->'browserSession', 'writing', true))
                        AND d.result_json->>'schemaVersion' = '1' AND (d.result_json->>'operationID')::uuid = d.operation_id
                        AND (d.result_json->>'sequence')::bigint = d.candidate
                        AND d.result_json->>'reservationDigest' = encode(d.reservation, 'base64')
                        AND (d.result_json #>> '{binding,environmentID}')::uuid = d.environment_id
                        AND (d.result_json #>> '{binding,datasetGeneration}')::uuid = d.generation
                        AND (d.result_json #>> '{binding,writerEpoch}')::bigint = d.epoch
                        AND ((env.active AND a.id = (r.effect->>'auditID')::uuid AND a.executing_client_id IS NOT NULL
                            AND (extract(epoch FROM a.occurred_at) * 1000000)::bigint = (r.effect->>'effectiveAtMicroseconds')::bigint
                            AND NOT EXISTS (SELECT FROM public.browser_export_transfers t WHERE t.session_key = binding
                                AND (t.issuer, t.subject, t.client_id) IS DISTINCT FROM (a.actor_issuer, a.actor_subject, a.executing_client_id))
                            AND (affected IS NULL OR EXISTS (SELECT FROM jsonb_array_elements(d.request_json->'transfers') x
                                WHERE (x->>'id')::uuid = affected AND x->>'predecessor' = predecessor)))
                            OR (NOT env.active AND a.correlation_id = (r.effect->>'auditID')::uuid
                                AND a.actor_issuer = 'urn:trove:recovery' AND a.actor_subject = 'browser-close-replay'))
                        AND NOT EXISTS (
                            SELECT FROM jsonb_array_elements(d.request_json->'transfers') x
                            WHERE NOT EXISTS (
                                SELECT FROM public.browser_export_transfers t JOIN public.study_export_files f ON f.id = t.export_id
                                JOIN public.recovery_browser_transfers b ON b.id = t.id AND b.session_key = t.session_key
                                    AND b.study_id = t.study_id AND b.export_id = t.export_id AND b.attempt_id = f.attempt_id
                                    AND b.principal_id = (d.request_json->>'principalID')::uuid AND b.descriptor_digest = sha256(t.descriptor)
                                    AND b.environment_id = d.environment_id AND b.generation = d.generation
                                    AND b.epoch = (x->>'mintEpoch')::bigint AND b.epoch <= d.epoch
                                    AND NOT b.retired AND b.delivery_id IS NULL AND b.confirmed_bytes = t.bytes_sent
                                WHERE t.id = (x->>'id')::uuid AND t.session_key = binding AND t.state = 'cancelled'
                                    AND x->>'predecessor' IN ('awaiting', 'streaming', 'ready')
                                    AND (b.authorized_state = x->>'predecessor' OR (NOT env.active AND (
                                        b.authorized_state = 'awaiting' OR (b.authorized_state = 'streaming' AND x->>'predecessor' = 'ready')
                                    )))
                                    AND t.study_id = (x->>'studyID')::uuid AND t.export_id = (x->>'exportID')::uuid
                                    AND f.attempt_id = (x->>'attemptID')::uuid
                            )
                        )
                ) <> 1 THEN RAISE EXCEPTION 'Browser close requires its recovery decision'; END IF;
            RETURN NULL;
        END;
        $$
        """
}
