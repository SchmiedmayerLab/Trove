// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import SQLKit


extension CreateClinicalEvents {
    /// Child surfaces whose inserts are limited to admitted sources. The finalization writer passes the first eight.
    private static let taskObservationChildren: [(relation: String, finalizationWriter: Bool)] = [
        ("clinical_source_records", true), ("clinical_record_events", true), ("clinical_output_bindings", true),
        ("clinical_event_nodes", true), ("clinical_point_facts", true), ("clinical_questionnaire_contexts", true),
        ("clinical_point_derivations", true), ("study_data_grants", true), ("clinical_output_dependencies", false),
        ("clinical_event_representations", false), ("clinical_attribution_commands", false), ("clinical_record_retractions", false),
        ("clinical_retraction_reversals", false)
    ]

    private static let taskObservationTriggers: [SQLQueryString] = [
        """
        REVOKE ALL ON FUNCTION public.trove_guard_task_observation_child(), public.trove_require_task_observation_header_custody(),
            public.trove_require_task_observation_graph_draft() FROM PUBLIC
        """,
        """
        ALTER FUNCTION public.trove_require_task_observation_header_custody() OWNER TO trove_task_finalization_owner_draft
        """,
        """
        ALTER FUNCTION public.trove_require_task_observation_graph_draft() OWNER TO trove_task_finalization_owner_draft
        """,
        """
        CREATE CONSTRAINT TRIGGER task_observation_header_custody AFTER INSERT ON public.clinical_events
        DEFERRABLE INITIALLY DEFERRED FOR EACH ROW WHEN (\(CreateTaskObservationFinalization.finalizationWriter))
        EXECUTE FUNCTION public.trove_require_task_observation_header_custody()
        """,
        """
        ALTER TABLE public.clinical_events ENABLE ALWAYS TRIGGER task_observation_header_custody
        """,
        """
        CREATE CONSTRAINT TRIGGER task_observation_graph_custody AFTER INSERT ON public.clinical_events
        DEFERRABLE INITIALLY DEFERRED FOR EACH ROW WHEN (\(CreateTaskObservationFinalization.finalizationWriter))
        EXECUTE FUNCTION public.trove_require_task_observation_graph_draft()
        """,
        """
        ALTER TABLE public.clinical_events ENABLE ALWAYS TRIGGER task_observation_graph_custody
        """
    ]

    /// Closes the event graph to task sources and requires the finalization writer's complete custody at commit.
    /// The definer routines belong to the isolated finalization owner, which must exist before the schema is created.
    static func createTaskObservationFinalizationTriggers(on sql: any SQLDatabase) async throws {
        guard sql.dialect.name == "postgresql" else { throw AuditError.unsupportedDatabase }
        try await CreateTaskObservationFinalization.requirePrivilegedInstaller(on: sql)
        for function in [guardTaskObservationChild, requireHeaderCustody, requireGraph] {
            try await sql.raw(function).run()
        }
        for statement in taskObservationTriggers {
            try await sql.raw(statement).run()
        }
        for child in taskObservationChildren {
            try await createTaskObservationChildAdmission(on: child.relation, finalizationWriter: child.finalizationWriter, sql: sql)
        }
    }

    /// Admits only participant-app and server-worker sources, and the finalization writer where it writes.
    static func createTaskObservationChildAdmission(on relation: String, finalizationWriter: Bool, sql: any SQLDatabase) async throws {
        let writers: SQLQueryString = finalizationWriter ? "WHEN (\(CreateTaskObservationFinalization.otherWriters))" : ""
        try await sql.raw("""
            CREATE TRIGGER task_observation_child_admission BEFORE INSERT ON public.\(ident: relation)
            FOR EACH ROW \(writers) EXECUTE FUNCTION public.trove_guard_task_observation_child()
            """)
            .run()
        try await sql.raw("ALTER TABLE public.\(ident: relation) ENABLE ALWAYS TRIGGER task_observation_child_admission").run()
    }
}


extension CreateClinicalEvents {
    // Native and provider writers retain their existing inserts. The task branch stays closed on every child surface.
    private static let guardTaskObservationChild: SQLQueryString = """
        CREATE FUNCTION public.trove_guard_task_observation_child() RETURNS trigger
        LANGUAGE plpgsql SECURITY INVOKER SET search_path = pg_catalog AS $$
        DECLARE
            owner_source uuid;
        BEGIN
            CASE TG_TABLE_NAME
                WHEN 'clinical_event_representations' THEN
                    SELECT source_id INTO owner_source FROM public.clinical_events WHERE id = NEW.event_id;
                WHEN 'clinical_retraction_reversals' THEN
                    SELECT source_id INTO owner_source FROM public.clinical_record_retractions WHERE event_id = NEW.retraction_event_id;
                WHEN 'clinical_recording_attachments' THEN
                    SELECT n.source_id INTO owner_source
                    FROM public.clinical_event_nodes n
                    JOIN public.recording_transfer_receipts r ON r.artifact_id = NEW.artifact_id
                    JOIN public.recording_transfer_attempts a ON a.artifact_id = r.artifact_id
                    JOIN public.recording_transfers t ON t.id = a.transfer_row_id AND t.source_id = n.source_id
                    WHERE n.id = NEW.node_id;
                ELSE
                    owner_source := NEW.source_id;
            END CASE;
            IF EXISTS (
                SELECT 1 FROM public.source_bindings WHERE id = owner_source AND kind IN ('participant-app', 'server-worker')
            ) THEN
                RETURN NEW;
            END IF;
            RAISE EXCEPTION 'Clinical child source is outside admission scope' USING ERRCODE = '23514';
        END;
        $$
        """

    // The active record, exact graph node identities, point grants, and their audits must agree at transaction end.
    private static let requireHeaderCustody: SQLQueryString = """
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

    private static let requireGraph: SQLQueryString = """
        CREATE FUNCTION public.trove_require_task_observation_graph_draft() RETURNS trigger
        LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
        DECLARE
            context_id uuid;
            point_count bigint;
        BEGIN
            SELECT c.node_id INTO STRICT context_id FROM public.clinical_questionnaire_contexts c
            WHERE c.event_id = NEW.id AND c.source_id = NEW.source_id;
            SELECT count(*) INTO point_count FROM public.clinical_point_facts p WHERE p.event_id = NEW.id;
            IF point_count = 0 OR (
                SELECT count(*) FROM public.clinical_point_derivations d WHERE d.event_id = NEW.id
            ) <> point_count OR EXISTS (
                SELECT 1 FROM public.clinical_point_facts p WHERE p.event_id = NEW.id AND NOT EXISTS (
                    SELECT 1 FROM public.clinical_point_derivations d
                    WHERE d.node_id = p.node_id AND d.event_id = NEW.id AND d.source_id = NEW.source_id
                        AND d.ordinal = 0 AND d.target_node_id = context_id
                )
            ) THEN RAISE EXCEPTION 'Task observation graph is incomplete' USING ERRCODE = '23514'; END IF;
            RETURN NULL;
        EXCEPTION WHEN no_data_found OR too_many_rows THEN
            RAISE EXCEPTION 'Task observation graph requires exactly one questionnaire context' USING ERRCODE = '23514';
        END;
        $$
        """
}
