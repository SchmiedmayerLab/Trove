// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import SQLKit


/// Prerequisites installed first by the PostgreSQL finalization migration.
/// The custody binding constraint and clinical header admission trigger stay closed to task writes.
struct CreateTaskObservationFinalizationGate: AsyncMigration {
    static let children = [
        "clinical_source_records", "clinical_record_events", "clinical_output_bindings", "clinical_event_nodes",
        "clinical_point_facts", "clinical_questionnaire_contexts", "clinical_point_derivations", "clinical_output_dependencies",
        "study_data_grants", "clinical_event_representations", "clinical_attribution_commands",
        "clinical_record_retractions", "clinical_retraction_reversals", "clinical_recording_attachments"
    ]

    func prepare(on database: any Database) async throws {
        try await database.transaction { transaction in
            guard let sql = transaction as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
            guard sql.dialect.name == "postgresql" else {
                return
            }

            try await sql.raw(Self.requireReceipt).run()
            try await sql.raw(Self.guardChild).run()
            try await sql.raw("""
                REVOKE ALL ON FUNCTION public.trove_require_task_observation_receipt(uuid, uuid, bigint, text),
                    public.trove_guard_task_observation_child() FROM PUBLIC
                """)
                .run()
            for relation in Self.children {
                try await sql.raw("""
                    CREATE TRIGGER task_observation_child_admission BEFORE INSERT ON public.\(ident: relation)
                    FOR EACH ROW EXECUTE FUNCTION public.trove_guard_task_observation_child()
                    """)
                    .run()
                try await sql.raw("""
                    ALTER TABLE public.\(ident: relation) ENABLE ALWAYS TRIGGER task_observation_child_admission
                    """)
                    .run()
            }
        }
    }

    func revert(on database: any Database) async throws {
        try await database.transaction { transaction in
            guard let sql = transaction as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
            guard sql.dialect.name == "postgresql" else {
                return
            }

            for relation in Self.children.reversed() {
                try await sql.raw("DROP TRIGGER task_observation_child_admission ON public.\(ident: relation)").run()
            }
            try await sql.raw("""
                DROP FUNCTION public.trove_guard_task_observation_child(),
                    public.trove_require_task_observation_receipt(uuid, uuid, bigint, text)
                """)
                .run()
        }
    }
}


extension CreateTaskObservationFinalizationGate {
    // The caller must hold this check and the eventual writes in one transaction. Receipt and session are immutable.
    // The caller owns validation of the retained object bytes and consent-at-start timeline.
    private static let requireReceipt: SQLQueryString = """
        CREATE FUNCTION public.trove_require_task_observation_receipt(
            wanted_completion uuid, wanted_source uuid, wanted_version bigint, wanted_receipt text
        ) RETURNS void
        LANGUAGE plpgsql SECURITY INVOKER SET search_path = pg_catalog AS $$
        DECLARE
            owner_enrollment uuid;
            owner_participant uuid;
            owner_study uuid;
        BEGIN
            IF pg_catalog.current_setting('transaction_isolation') <> 'read committed' THEN
                RAISE EXCEPTION 'Receipt finalization requires read committed' USING ERRCODE = '25000';
            END IF;

            SELECT e.id, e.participant_id, e.study_id
            INTO owner_enrollment, owner_participant, owner_study
            FROM public.task_observation_derivations d
            JOIN public.enrollments e ON e.id = d.enrollment_id
            WHERE d.completion_id = wanted_completion;

            -- Match the owner order in TaskObservationDerivationStore and lock before reading authority.
            PERFORM 1 FROM public.participants WHERE id = owner_participant FOR UPDATE;
            IF FOUND THEN
                PERFORM 1 FROM public.enrollments WHERE id = owner_enrollment AND participant_id = owner_participant
                    AND study_id = owner_study AND withdrawn_at IS NULL FOR UPDATE;
            END IF;
            IF FOUND THEN
                PERFORM 1 FROM public.studies WHERE id = owner_study FOR UPDATE;
            END IF;
            IF FOUND THEN
                PERFORM 1 FROM public.source_bindings WHERE id = wanted_source AND participant_id = owner_participant
                    AND kind = 'task-response-worker' AND repository_kind = 'questionnaire-response'
                    AND revoked_at IS NULL FOR SHARE;
            END IF;
            IF FOUND THEN
                -- Serving can hold this row before its trigger requests enrollment. Do not wait in the opposite order.
                PERFORM 1 FROM public.task_observation_derivations WHERE completion_id = wanted_completion
                    AND enrollment_id = owner_enrollment AND source_id = wanted_source AND clinical_event_id IS NULL
                    FOR UPDATE NOWAIT;
            END IF;
            IF NOT FOUND THEN
                RAISE EXCEPTION 'Receipt is outside finalization scope' USING ERRCODE = '23514';
            END IF;

            PERFORM 1
            FROM public.task_observation_derivations d
            JOIN public.enrollments e ON e.id = d.enrollment_id
            JOIN public.studies st ON st.id = e.study_id
            JOIN public.task_observation_sources scope ON scope.enrollment_id = e.id AND scope.source_id = d.source_id
                AND scope.study_id = e.study_id AND scope.participant_id = e.participant_id
            JOIN public.source_bindings src ON src.id = scope.source_id
            JOIN public.task_completions c ON c.id = d.completion_id AND c.task_id = d.task_id
            JOIN public.task_sessions s ON s.id = c.session_id AND s.task_id = c.task_id
            JOIN public.task_occurrences t ON t.id = c.task_id AND t.enrollment_id = e.id
            JOIN public.published_studies p ON p.id = t.publication_id AND p.study_id = e.study_id
            JOIN public.stored_artifacts a ON a.id = c.response_artifact_id AND a.owner_id = e.id
                AND a.study_id = e.study_id AND a.group_id = st.group_id
            CROSS JOIN LATERAL (SELECT c.receipt::jsonb AS receipt, s.evidence::jsonb AS session) evidence
            JOIN public.enrollment_consents consent ON consent.id = (evidence.session ->> 'consentID')::uuid
                AND consent.enrollment_id = e.id AND consent.revision = p.revision
            WHERE d.completion_id = wanted_completion AND c.version = wanted_version
                AND pg_catalog.convert_to(c.receipt, 'UTF8') = pg_catalog.convert_to(wanted_receipt, 'UTF8')
                AND (evidence.receipt ->> 'id')::uuid = c.id
                AND evidence.receipt ->> 'taskId' = c.task_id
                AND (evidence.receipt ->> 'sessionId')::uuid = s.id
                AND (evidence.receipt ->> 'consentId')::uuid = consent.id
                AND (evidence.receipt ->> 'revision')::integer = p.revision
                AND (consent.presentation_proof ->> 'presentationID')::uuid = p.id
                AND (evidence.session #>> '{instrument,studyID}')::uuid = p.study_id
                AND (evidence.session #>> '{instrument,publicationID}')::uuid = p.id
                AND (evidence.session #>> '{instrument,artifactID}')::uuid = p.artifact_id
                AND (evidence.session #>> '{instrument,revision}')::integer = p.revision
                AND evidence.receipt ->> 'questionnaireSHA256' = evidence.session #>> '{instrument,sha256}'
                AND evidence.receipt ->> 'responseSHA256' = a.digest
                AND evidence.receipt -> 'subjectIdentifier' = evidence.session -> 'subjectIdentifier'
                AND evidence.receipt #>> '{subjectIdentifier,system}' = src.participant_identifier_system
                AND evidence.receipt #>> '{subjectIdentifier,value}' = src.participant_identifier_value
                AND evidence.receipt ->> 'language' = evidence.session ->> 'language'
                AND evidence.receipt -> 'performanceWindow' = evidence.session -> 'window'
                AND a.purpose = 'taskResponse' AND a.state = 'retained' AND a.byte_count > 0
            FOR SHARE OF a;
            IF NOT FOUND THEN
                RAISE EXCEPTION 'Receipt evidence does not match finalization scope' USING ERRCODE = '23514';
            END IF;
        END;
        $$
        """

    // Native and provider writers retain their existing inserts. The task branch stays closed on every child surface.
    private static let guardChild: SQLQueryString = """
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
}
