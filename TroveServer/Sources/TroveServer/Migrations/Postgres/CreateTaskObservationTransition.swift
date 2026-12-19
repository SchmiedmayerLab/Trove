// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import SQLKit


/// The PostgreSQL header transition runs inside the complete finalization migration.
struct CreateTaskObservationTransition: AsyncMigration {
    let name = "TroveServer.CreateTaskObservationFinalizationTransition"

    func prepare(on database: any Database) async throws {
        try await database.transaction { transaction in
            guard let sql = transaction as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
            guard sql.dialect.name == "postgresql" else {
                return
            }

            try await sql.raw(Self.lockForDDL).run()
            let prerequisites = try await sql.raw("""
                SELECT \(DatabaseRuntimePrivileges.taskObservationChildGuardsQuery)
                    AND pg_catalog.to_regprocedure('public.trove_guard_task_observation_child()') IS NOT NULL AS ready
                """)
                .first()
            guard let prerequisites, try prerequisites.decode(column: "ready", as: Bool.self) else {
                throw ServerError.conflict("Task observation child guards are incomplete")
            }
            try await sql.raw(Self.openHeaderAndBind).run()
            try await sql.raw(Self.guardBinding).run()
            try await sql.raw(Self.requireCustodyAtCommit).run()
            for statement in Self.install {
                try await sql.raw(statement).run()
            }
        }
    }

    func revert(on database: any Database) async throws {
        try await database.transaction { transaction in
            guard let sql = transaction as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
            guard sql.dialect.name == "postgresql" else {
                return
            }

            try await sql.raw(Self.lockForDDL).run()
            for statement in Self.restore {
                try await sql.raw(statement).run()
            }
        }
    }
}


extension CreateTaskObservationTransition {
    private static let openHeaderAndBind: SQLQueryString = """
        CREATE FUNCTION public.trove_bind_task_observation_header(
            completion uuid, source uuid, version bigint, receipt text,
            event uuid, event_system text, event_value text, bundle bytea, validator text, intent text
        ) RETURNS uuid
        LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
        DECLARE
            payload jsonb;
            entry_count integer;
        BEGIN
            IF current_user <> 'trove_task_finalization_owner_draft'
                OR session_user <> 'trove_task_finalization_worker_draft'
                OR NOT EXISTS (
                    SELECT 1 FROM pg_catalog.pg_roles r WHERE r.rolname = current_user
                    AND NOT (r.rolcanlogin OR r.rolsuper OR r.rolcreatedb OR r.rolcreaterole
                        OR r.rolreplication OR r.rolbypassrls OR r.rolinherit)
                    AND NOT EXISTS (
                        SELECT 1 FROM pg_catalog.pg_auth_members m WHERE m.member = r.oid OR m.roleid = r.oid
                    )
                )
            THEN
                RAISE EXCEPTION 'Receipt finalization requires the isolated worker' USING ERRCODE = '42501';
            END IF;

            PERFORM public.trove_require_task_observation_receipt(completion, source, version, receipt);
            payload := pg_catalog.convert_from(bundle, 'UTF8')::jsonb;
            IF payload ->> 'resourceType' IS DISTINCT FROM 'Bundle'
                OR pg_catalog.jsonb_typeof(payload -> 'entry') IS DISTINCT FROM 'array'
            THEN
                RAISE EXCEPTION 'Receipt finalization requires an exchange Bundle' USING ERRCODE = '23514';
            END IF;
            entry_count := pg_catalog.jsonb_array_length(payload -> 'entry');

            INSERT INTO public.clinical_events (
                id, source_id, identifier_system, identifier_value, raw_bytes, raw_sha256,
                validator_identity, target_intent, received_at, node_count
            ) VALUES (
                event, source, event_system, event_value, bundle, pg_catalog.encode(pg_catalog.sha256(bundle), 'hex'),
                validator, intent, pg_catalog.clock_timestamp(), entry_count
            );

            UPDATE public.task_observation_derivations d SET clinical_event_id = event
            WHERE d.completion_id = completion AND d.source_id = source AND d.clinical_event_id IS NULL;
            IF NOT FOUND THEN
                RAISE EXCEPTION 'Receipt finalization lost its pending binding' USING ERRCODE = '23514';
            END IF;
            RETURN event;
        END;
        $$
        """

    private static let guardBinding: SQLQueryString = """
        CREATE FUNCTION public.trove_guard_task_observation_header_binding() RETURNS trigger
        LANGUAGE plpgsql SET search_path = pg_catalog AS $$
        BEGIN
            IF TG_OP = 'INSERT' THEN
                RAISE EXCEPTION 'Worker cannot enqueue a receipt' USING ERRCODE = '23514';
            END IF;
            IF session_user = 'trove_task_finalization_worker_draft'
                AND NOT EXISTS (
                    SELECT 1 FROM pg_catalog.pg_auth_members m
                    JOIN pg_catalog.pg_roles r ON r.oid IN (m.member, m.roleid)
                    WHERE r.rolname = current_user
                )
                AND OLD.clinical_event_id IS NULL AND NEW.clinical_event_id IS NOT NULL
                AND OLD.source_id IS NOT NULL AND NEW.source_id IS NOT DISTINCT FROM OLD.source_id
                AND NEW.completion_id IS NOT DISTINCT FROM OLD.completion_id
                AND NEW.task_id IS NOT DISTINCT FROM OLD.task_id
                AND NEW.enrollment_id IS NOT DISTINCT FROM OLD.enrollment_id
            THEN RETURN NEW; END IF;
            RAISE EXCEPTION 'Receipt binding is immutable' USING ERRCODE = '23514';
        END;
        $$
        """

    // The active record, exact graph node identities, point grants, and their audits must agree at transaction end.
    private static let requireCustodyAtCommit: SQLQueryString = """
        CREATE FUNCTION public.trove_require_task_observation_header_custody() RETURNS trigger
        LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
        DECLARE
            authority record;
            targets jsonb := NEW.target_intent::jsonb;
            entries jsonb := pg_catalog.convert_from(NEW.raw_bytes, 'UTF8')::jsonb -> 'entry';
            output_urls jsonb;
        BEGIN
            SELECT d.enrollment_id, e.participant_id, e.study_id, st.group_id, t.publication_id,
                (c.receipt::jsonb ->> 'consentId')::uuid AS consent_id,
                (c.receipt::jsonb ->> 'revision')::integer AS revision
            INTO authority
            FROM public.task_observation_derivations d
            JOIN public.task_completions c ON c.id = d.completion_id AND c.task_id = d.task_id
            JOIN public.task_occurrences t ON t.id = d.task_id AND t.enrollment_id = d.enrollment_id
            JOIN public.enrollments e ON e.id = d.enrollment_id
            JOIN public.studies st ON st.id = e.study_id
            WHERE d.clinical_event_id = NEW.id AND d.source_id = NEW.source_id;

            IF NOT FOUND OR pg_catalog.jsonb_typeof(targets) IS DISTINCT FROM 'array' THEN
                RAISE EXCEPTION 'Task event has no exact receipt authority' USING ERRCODE = '23514';
            END IF;
            output_urls := targets -> 0 -> 'outputFullUrls';
            IF pg_catalog.jsonb_array_length(targets) <> 1
                OR (targets -> 0 ->> 'consentId')::uuid IS DISTINCT FROM authority.consent_id
                OR pg_catalog.jsonb_typeof(output_urls) IS DISTINCT FROM 'array'
            THEN RAISE EXCEPTION 'Task event has no exact receipt target' USING ERRCODE = '23514'; END IF;

            IF pg_catalog.jsonb_array_length(output_urls) = 0
                OR pg_catalog.jsonb_array_length(output_urls) <> (
                    SELECT count(DISTINCT url) FROM pg_catalog.jsonb_array_elements_text(output_urls) AS urls(url)
                )
                OR NOT EXISTS (
                    SELECT 1 FROM public.clinical_record_events r
                    WHERE r.event_id = NEW.id AND r.source_id = NEW.source_id AND r.kind = 'active'
                )
                OR (SELECT count(*) FROM public.clinical_event_nodes n WHERE n.event_id = NEW.id) <> NEW.node_count
                OR EXISTS (
                    SELECT 1 FROM pg_catalog.jsonb_array_elements(entries) WITH ORDINALITY AS expected(entry, ordinal)
                    WHERE NOT EXISTS (
                        SELECT 1 FROM public.clinical_event_nodes n WHERE n.event_id = NEW.id AND n.source_id = NEW.source_id
                            AND n.ordinal = expected.ordinal - 1 AND n.full_url = expected.entry ->> 'fullUrl'
                            AND n.resource_type = expected.entry #>> '{resource,resourceType}'
                    )
                )
                OR NOT EXISTS (
                    SELECT 1 FROM public.audit_events a WHERE a.target_id = NEW.id AND a.action = 'clinical.event.accepted'
                        AND a.outcome = 'succeeded' AND a.scope_kind = 'participant_source'
                        AND a.participant_id = authority.participant_id AND a.source_binding_id = NEW.source_id
                )
            THEN RAISE EXCEPTION 'Task event custody is incomplete' USING ERRCODE = '23514'; END IF;

            IF (SELECT count(*) FROM public.clinical_point_facts p WHERE p.event_id = NEW.id)
                    <> pg_catalog.jsonb_array_length(output_urls)
                OR (SELECT count(*) FROM public.study_data_grants g WHERE g.event_id = NEW.id)
                    <> pg_catalog.jsonb_array_length(output_urls)
                OR EXISTS (
                    SELECT 1 FROM pg_catalog.jsonb_array_elements_text(output_urls) AS urls(url)
                    WHERE NOT EXISTS (
                        SELECT 1 FROM public.clinical_event_nodes n
                        JOIN public.clinical_point_facts p ON p.node_id = n.id AND p.event_id = n.event_id AND p.source_id = n.source_id
                        JOIN public.study_data_grants g ON g.node_id = n.id AND g.event_id = n.event_id AND g.source_id = n.source_id
                        JOIN public.audit_events a ON a.target_id = g.id AND a.action = 'study.data.granted'
                            AND a.scope_kind = 'study' AND a.study_id = g.study_id AND a.group_id = authority.group_id
                            AND a.outcome = 'succeeded' AND a.target_version = g.revision::text
                        WHERE n.event_id = NEW.id AND n.source_id = NEW.source_id AND n.full_url = urls.url
                            AND n.resource_type = 'Observation'
                            AND g.enrollment_id = authority.enrollment_id AND g.participant_id = authority.participant_id
                            AND g.study_id = authority.study_id AND g.publication_id = authority.publication_id
                            AND g.consent_id = authority.consent_id AND g.revision = authority.revision
                    )
                )
            THEN RAISE EXCEPTION 'Task event point or grant custody is incomplete' USING ERRCODE = '23514'; END IF;
            RETURN NULL;
        END;
        $$
        """
}


extension CreateTaskObservationTransition {
    private static let install: [SQLQueryString] = [
        """
        REVOKE ALL ON FUNCTION public.trove_bind_task_observation_header(uuid, uuid, bigint, text, uuid, text, text, bytea, text, text),
            public.trove_guard_task_observation_header_binding(), public.trove_require_task_observation_header_custody() FROM PUBLIC
        """,
        """
        ALTER FUNCTION public.trove_bind_task_observation_header(uuid, uuid, bigint, text, uuid, text, text, bytea, text, text)
            OWNER TO trove_task_finalization_owner_draft
        """,
        """
        ALTER FUNCTION public.trove_require_task_observation_header_custody() OWNER TO trove_task_finalization_owner_draft
        """,
        """
        DROP TRIGGER clinical_event_source_admission ON public.clinical_events
        """,
        """
        CREATE TRIGGER clinical_event_source_admission BEFORE INSERT ON public.clinical_events FOR EACH ROW
        WHEN (current_user <> 'trove_task_finalization_owner_draft'
            OR session_user <> 'trove_task_finalization_worker_draft')
        EXECUTE FUNCTION public.trove_guard_clinical_event_source_admission()
        """,
        """
        ALTER TABLE public.clinical_events ENABLE ALWAYS TRIGGER clinical_event_source_admission
        """,
        """
        DROP TRIGGER task_observation_derivation_transition ON public.task_observation_derivations
        """,
        """
        CREATE TRIGGER task_observation_derivation_transition BEFORE INSERT OR UPDATE ON public.task_observation_derivations FOR EACH ROW
        WHEN (current_user <> 'trove_task_finalization_owner_draft'
            OR session_user <> 'trove_task_finalization_worker_draft')
        EXECUTE FUNCTION public.trove_guard_task_observation_derivation()
        """,
        """
        ALTER TABLE public.task_observation_derivations ENABLE ALWAYS TRIGGER task_observation_derivation_transition
        """,
        """
        CREATE TRIGGER task_observation_header_binding BEFORE INSERT OR UPDATE ON public.task_observation_derivations FOR EACH ROW
        WHEN (current_user = 'trove_task_finalization_owner_draft'
            AND session_user = 'trove_task_finalization_worker_draft')
        EXECUTE FUNCTION public.trove_guard_task_observation_header_binding()
        """,
        """
        ALTER TABLE public.task_observation_derivations ENABLE ALWAYS TRIGGER task_observation_header_binding
        """,
        """
        CREATE CONSTRAINT TRIGGER task_observation_header_custody AFTER INSERT ON public.clinical_events
        DEFERRABLE INITIALLY DEFERRED FOR EACH ROW WHEN (current_user = 'trove_task_finalization_owner_draft'
            AND session_user = 'trove_task_finalization_worker_draft')
        EXECUTE FUNCTION public.trove_require_task_observation_header_custody()
        """,
        """
        ALTER TABLE public.clinical_events ENABLE ALWAYS TRIGGER task_observation_header_custody
        """,
        """
        ALTER TABLE public.task_observation_derivations DROP CONSTRAINT task_observation_finalization_closed
        """
    ]

    private static let lockForDDL: SQLQueryString = """
        LOCK TABLE public.clinical_events, public.task_observation_derivations IN ACCESS EXCLUSIVE MODE NOWAIT
        """

    private static let restore: [SQLQueryString] = [
        """
        ALTER TABLE public.task_observation_derivations
            ADD CONSTRAINT task_observation_finalization_closed CHECK (clinical_event_id IS NULL)
        """,
        """
        DROP TRIGGER task_observation_header_custody ON public.clinical_events
        """,
        """
        DROP TRIGGER task_observation_header_binding ON public.task_observation_derivations
        """,
        """
        DROP TRIGGER clinical_event_source_admission ON public.clinical_events
        """,
        """
        CREATE TRIGGER clinical_event_source_admission BEFORE INSERT ON public.clinical_events FOR EACH ROW
        EXECUTE FUNCTION public.trove_guard_clinical_event_source_admission()
        """,
        """
        ALTER TABLE public.clinical_events ENABLE ALWAYS TRIGGER clinical_event_source_admission
        """,
        """
        DROP TRIGGER task_observation_derivation_transition ON public.task_observation_derivations
        """,
        """
        CREATE TRIGGER task_observation_derivation_transition BEFORE INSERT OR UPDATE ON public.task_observation_derivations FOR EACH ROW
        EXECUTE FUNCTION public.trove_guard_task_observation_derivation()
        """,
        """
        ALTER TABLE public.task_observation_derivations ENABLE ALWAYS TRIGGER task_observation_derivation_transition
        """,
        """
        DROP FUNCTION public.trove_bind_task_observation_header(uuid, uuid, bigint, text, uuid, text, text, bytea, text, text),
            public.trove_guard_task_observation_header_binding(), public.trove_require_task_observation_header_custody()
        """
    ]
}
