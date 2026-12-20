// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import SQLKit


extension CreateRecoveryGates {
    /// The original JSON fields keep their meaning. New rows use the same typed key and ancestry on every SQL path.
    private static let scopeRows: SQLQueryString = """
        SELECT s.*, CASE
            WHEN browser_session IS NOT NULL THEN
                CASE WHEN num_nonnulls(team, study, participant, enrollment, source, registration, artifact,
                    provider_registration, provider_connection, inference_route, inference_connection) = 0
                    AND browser_session = jsonb_build_object('id', browser_session->>'id', 'namespace', browser_session->>'namespace')
                    THEN 11 END
            WHEN inference_route IS NOT NULL AND provider_registration IS NULL AND provider_connection IS NULL
                AND study IS NULL AND participant IS NULL AND enrollment IS NULL AND source IS NULL
                AND registration IS NULL AND artifact IS NULL THEN
                CASE WHEN inference_connection IS NULL AND team IS NULL THEN 9
                     WHEN inference_connection IS NOT NULL AND team IS NOT NULL THEN 10 END
            WHEN inference_route IS NOT NULL OR inference_connection IS NOT NULL THEN NULL
            WHEN provider_registration IS NOT NULL AND team IS NULL AND study IS NULL AND enrollment IS NULL
                AND registration IS NULL AND artifact IS NULL THEN
                CASE WHEN provider_connection IS NULL AND participant IS NULL AND source IS NULL THEN 7
                     WHEN provider_connection IS NOT NULL AND participant IS NOT NULL AND source IS NOT NULL THEN 8 END
            WHEN provider_registration IS NOT NULL OR provider_connection IS NOT NULL THEN NULL
            WHEN team IS NOT NULL AND participant IS NULL AND enrollment IS NULL AND source IS NULL AND registration IS NULL THEN
                CASE WHEN study IS NULL AND artifact IS NULL THEN 0
                     WHEN study IS NOT NULL AND artifact IS NULL THEN 1
                     WHEN study IS NOT NULL AND artifact IS NOT NULL THEN 6 END
            WHEN team IS NOT NULL AND study IS NOT NULL AND participant IS NOT NULL AND enrollment IS NOT NULL
                AND source IS NULL AND registration IS NULL AND artifact IS NULL THEN 2
            WHEN team IS NULL AND study IS NULL AND participant IS NOT NULL AND enrollment IS NULL THEN
                CASE WHEN source IS NULL AND registration IS NULL AND artifact IS NULL THEN 3
                     WHEN source IS NOT NULL AND registration IS NULL AND artifact IS NULL THEN 4
                     WHEN source IS NOT NULL AND registration IS NOT NULL AND artifact IS NULL THEN 5
                     WHEN source IS NOT NULL AND registration IS NULL AND artifact IS NOT NULL THEN 6 END
            END AS kind,
            coalesce((browser_session->>'id')::uuid, inference_connection, inference_route, provider_connection,
                provider_registration, artifact,
                registration, enrollment, source, study, team, participant) AS id,
            CASE WHEN browser_session IS NOT NULL THEN (browser_session->>'namespace')::uuid
                WHEN registration IS NOT NULL THEN participant
                ELSE coalesce(inference_connection, inference_route, provider_connection, provider_registration, artifact,
                    enrollment, source, study, team, participant) END AS namespace
        FROM jsonb_to_recordset(keys) AS s(team uuid, study uuid, participant uuid, enrollment uuid,
            source uuid, registration uuid, artifact uuid, provider_registration uuid, provider_connection uuid,
            inference_route uuid, inference_connection uuid, browser_session jsonb, writing boolean)
        """

    /// Every branch takes the same locks. A second statement after each wait sees committed pending rows.
    static let gate: SQLQueryString = """
        CREATE FUNCTION public.trove_recovery_gate(
            action text, env uuid, dataset uuid, writer bigint, keys jsonb, op uuid, payload bytea, result_bytes bytea
        ) RETURNS text LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
        DECLARE
            k record;
            prior public.recovery_operations%ROWTYPE;
            actual_team uuid;
            actual_participant uuid;
            actual_source uuid;
            actual_provider_registration uuid;
            actual_provider_source_valid boolean;
            actual_inference_route uuid;
            actual_artifact record;
            extended boolean;
            finalizing boolean := action IN ('finish_effect', 'finish_plan', 'finish_register', 'decide', 'decide_missing', 'decide_deleted');
            missing boolean := false;
        BEGIN
            IF current_setting('transaction_isolation') <> 'read committed' THEN RETURN 'invalid'; END IF;
            PERFORM 1 FROM public.recovery_environment
                WHERE environment_id = env AND generation = dataset AND epoch = writer AND active FOR SHARE;
            IF NOT FOUND THEN RETURN 'inactive'; END IF;
            IF action IS NULL OR jsonb_typeof(keys) IS DISTINCT FROM 'array' THEN RETURN 'invalid'; END IF;
            IF jsonb_array_length(keys) = 0 OR EXISTS (
                SELECT FROM jsonb_array_elements(keys) AS entry(value)
                WHERE jsonb_typeof(value) IS DISTINCT FROM 'object'
                    OR (value - ARRAY['team', 'study', 'participant', 'enrollment', 'source', 'registration', 'artifact',
                        'provider_registration', 'provider_connection', 'inference_route', 'inference_connection', 'browser_session', 'writing'])
                        <> '{}'::jsonb
            ) THEN RETURN 'invalid'; END IF;

            IF (SELECT count(DISTINCT (kind, id, namespace)) FROM (\(CreateRecoveryGates.scopeRows)) s) <> jsonb_array_length(keys)
                THEN RETURN 'invalid'; END IF;
            SELECT EXISTS (SELECT FROM (\(CreateRecoveryGates.scopeRows)) s WHERE s.kind >= 3) INTO extended;
            FOR k IN SELECT * FROM (\(CreateRecoveryGates.scopeRows)) s ORDER BY kind, id, namespace
            LOOP
                IF k.kind IS NULL OR k.id IS NULL OR k.namespace IS NULL OR k.writing IS NULL
                    OR (k.kind IN (1, 2, 6, 10) AND k.team IS NOT NULL AND NOT EXISTS (
                        SELECT FROM (\(CreateRecoveryGates.scopeRows)) parent WHERE parent.kind = 0 AND parent.id = k.team
                    )) OR (k.kind IN (2, 6) AND k.study IS NOT NULL AND NOT EXISTS (
                        SELECT FROM (\(CreateRecoveryGates.scopeRows)) parent WHERE parent.kind = 1 AND parent.team = k.team AND parent.id = k.study
                    )) OR (k.kind IN (4, 5, 6, 8) AND k.source IS NOT NULL AND NOT EXISTS (
                        SELECT FROM (\(CreateRecoveryGates.scopeRows)) parent WHERE parent.kind = 3 AND parent.id = k.participant
                    )) OR (k.kind IN (5, 6, 8) AND k.source IS NOT NULL AND NOT EXISTS (
                        SELECT FROM (\(CreateRecoveryGates.scopeRows)) parent WHERE parent.kind = 4 AND parent.participant = k.participant
                            AND parent.id = k.source
                    )) OR (k.kind = 8 AND NOT EXISTS (
                        SELECT FROM (\(CreateRecoveryGates.scopeRows)) parent WHERE parent.kind = 7 AND parent.id = k.provider_registration
                    )) OR (k.kind = 10 AND NOT EXISTS (
                        SELECT FROM (\(CreateRecoveryGates.scopeRows)) parent WHERE parent.kind = 9 AND parent.id = k.inference_route
                    )) THEN RETURN 'invalid'; END IF;
                INSERT INTO public.recovery_scopes VALUES (k.kind, k.id, k.namespace, k.team,
                    CASE WHEN k.kind IN (2, 6) THEN k.study END, k.participant,
                    CASE WHEN k.kind IN (5, 6, 8) THEN k.source END, k.provider_registration, k.inference_route) ON CONFLICT DO NOTHING;
                IF k.writing THEN
                    PERFORM 1 FROM public.recovery_scopes
                        WHERE (scope_kind, scope_id, scope_namespace) = (k.kind, k.id, k.namespace)
                            AND (team_id, study_id, participant_id, source_id, provider_registration_id, inference_route_id) IS NOT DISTINCT FROM
                                (k.team, CASE WHEN k.kind IN (2, 6) THEN k.study END, k.participant,
                                    CASE WHEN k.kind IN (5, 6, 8) THEN k.source END, k.provider_registration, k.inference_route) FOR UPDATE;
                ELSE
                    PERFORM 1 FROM public.recovery_scopes
                        WHERE (scope_kind, scope_id, scope_namespace) = (k.kind, k.id, k.namespace)
                            AND (team_id, study_id, participant_id, source_id, provider_registration_id, inference_route_id) IS NOT DISTINCT FROM
                                (k.team, CASE WHEN k.kind IN (2, 6) THEN k.study END, k.participant,
                                    CASE WHEN k.kind IN (5, 6, 8) THEN k.source END, k.provider_registration, k.inference_route) FOR SHARE;
                END IF;
                IF NOT FOUND THEN RETURN 'invalid'; END IF;
            END LOOP;

            IF action NOT IN ('effect', 'finish_effect', 'plan', 'finish_plan') THEN
                IF op IS NULL OR payload IS NULL OR NOT EXISTS (
                    SELECT FROM jsonb_to_recordset(keys) AS s(writing boolean) WHERE writing
                ) THEN RETURN 'invalid'; END IF;
                -- Never wait on an external reservation attempt under scope locks.
                SELECT * INTO prior FROM public.recovery_operations WHERE operation_id = op FOR UPDATE NOWAIT;
                IF FOUND THEN
                    IF (prior.environment_id, prior.generation, prior.epoch, prior.request, prior.scopes)
                       IS DISTINCT FROM (env, dataset, writer, payload, keys) THEN RETURN 'mismatch'; END IF;
                    IF NOT prior.sealed AND (
                        SELECT count(*) FROM public.recovery_pending p
                        JOIN (\(CreateRecoveryGates.scopeRows)) s
                            ON (p.scope_kind, p.scope_id, p.scope_namespace) = (s.kind, s.id, s.namespace)
                            AND p.writing = s.writing
                        WHERE p.operation_id = op
                    ) <> jsonb_array_length(keys) THEN RETURN 'mismatch'; END IF;
                    IF action = 'register' THEN RETURN 'retry'; END IF;
                    IF action = 'seal' AND result_bytes IS NOT NULL AND prior.outbox = result_bytes THEN
                        UPDATE public.recovery_operations SET sealed = true WHERE operation_id = op;
                        DELETE FROM public.recovery_pending WHERE operation_id = op;
                        RETURN 'sealed';
                    END IF;
                    IF action <> 'finish_register' AND (
                        action NOT IN ('claim', 'claim_missing', 'decide', 'decide_missing', 'decide_deleted')
                        OR prior.winner IS NULL OR prior.winner <> prior.reservation OR prior.outbox IS NOT NULL
                        OR prior.attempt_id IS NOT NULL
                    ) THEN RETURN 'invalid'; END IF;
                ELSIF action <> 'register' THEN RETURN 'invalid';
                END IF;
            ELSIF op IS NOT NULL THEN RETURN 'invalid';
            END IF;

            IF EXISTS (
                SELECT FROM (\(CreateRecoveryGates.scopeRows)) s
                JOIN public.recovery_pending p ON (p.scope_kind, p.scope_id, p.scope_namespace) = (s.kind, s.id, s.namespace)
                WHERE (p.writing OR s.writing) AND p.operation_id IS DISTINCT FROM op
            ) THEN RETURN 'pending'; END IF;

            -- Registration closes admission. A claimed restriction must drain every intersecting
            -- response write, including a final segment already handed to the transport.
            IF action IN ('claim', 'claim_missing', 'decide', 'decide_missing', 'decide_deleted', 'effect', 'finish_effect') AND EXISTS (
                SELECT FROM public.recovery_browser_transfers b
                JOIN (\(CreateRecoveryGates.scopeRows)) s ON s.writing AND (
                    (s.kind = 11
                        AND b.session_key = replace((s.id::text || s.namespace::text), '-', ''))
                    OR (s.kind = 0 AND b.team_id = s.id) OR (s.kind = 1 AND b.study_id = s.id)
                    OR (s.kind = 2 AND b.study_id = s.study AND EXISTS (
                        SELECT FROM jsonb_to_recordset(b.scopes) d(enrollment uuid, participant uuid)
                        WHERE d.enrollment = s.id OR d.participant = s.participant
                    ))
                ) WHERE b.delivery_id IS NOT NULL
            ) THEN RETURN 'pending'; END IF;

            -- Recheck domain ownership under the same scope locks. Acquire domain row locks at finalization,
            -- after the business callback has taken its own domain locks in order.
            FOR k IN SELECT * FROM (\(CreateRecoveryGates.scopeRows)) s ORDER BY kind, id, namespace
            LOOP
                IF k.kind = 11 THEN
                    -- A session may close before its first grant. The native transaction checks the full binding.
                    CONTINUE;
                ELSIF k.kind = 2 THEN
                    IF finalizing THEN
                        PERFORM 1 FROM public.enrollments WHERE id = k.enrollment AND study_id = k.study
                            AND participant_id = k.participant FOR SHARE NOWAIT;
                    ELSE
                        PERFORM 1 FROM public.enrollments WHERE id = k.enrollment AND study_id = k.study
                            AND participant_id = k.participant;
                    END IF;
                ELSIF k.kind = 0 THEN
                    IF finalizing THEN
                        PERFORM 1 FROM public.groups WHERE id = k.team FOR KEY SHARE NOWAIT;
                    ELSE
                        PERFORM 1 FROM public.groups WHERE id = k.team;
                    END IF;
                ELSIF k.kind = 1 THEN
                    IF finalizing THEN
                        SELECT group_id INTO actual_team FROM public.studies WHERE id = k.study FOR KEY SHARE NOWAIT;
                    ELSE
                        SELECT group_id INTO actual_team FROM public.studies WHERE id = k.study;
                    END IF;
                    IF FOUND AND actual_team IS DISTINCT FROM k.team THEN RETURN 'invalid'; END IF;
                ELSIF k.kind = 3 THEN
                    IF finalizing THEN
                        PERFORM 1 FROM public.participants WHERE id = k.participant FOR KEY SHARE NOWAIT;
                    ELSE
                        PERFORM 1 FROM public.participants WHERE id = k.participant;
                    END IF;
                ELSIF k.kind = 4 THEN
                    IF finalizing THEN
                        SELECT participant_id INTO actual_participant FROM public.source_bindings WHERE id = k.source FOR SHARE NOWAIT;
                    ELSE
                        SELECT participant_id INTO actual_participant FROM public.source_bindings WHERE id = k.source;
                    END IF;
                    IF FOUND AND actual_participant IS DISTINCT FROM k.participant THEN RETURN 'invalid'; END IF;
                ELSIF k.kind = 5 THEN
                    IF finalizing THEN
                        SELECT source_id INTO actual_source FROM public.source_installations
                            WHERE participant_id = k.participant AND registration_id = k.registration FOR SHARE NOWAIT;
                    ELSE
                        SELECT source_id INTO actual_source FROM public.source_installations
                            WHERE participant_id = k.participant AND registration_id = k.registration;
                    END IF;
                    IF FOUND AND actual_source IS DISTINCT FROM k.source THEN RETURN 'invalid'; END IF;
                ELSIF k.kind = 7 THEN
                    IF finalizing THEN
                        PERFORM 1 FROM public.provider_registrations WHERE id = k.provider_registration FOR SHARE NOWAIT;
                    ELSE
                        PERFORM 1 FROM public.provider_registrations WHERE id = k.provider_registration;
                    END IF;
                ELSIF k.kind = 8 THEN
                    IF finalizing THEN
                        SELECT c.registration_id, c.participant_id, c.source_id,
                            (s.kind = 'server-worker' AND s.repository_kind = r.configuration::jsonb->>'provider'
                                AND (r.configuration::jsonb->>'id')::uuid = r.id)
                            INTO actual_provider_registration, actual_participant, actual_source, actual_provider_source_valid
                            FROM public.provider_connections c JOIN public.provider_registrations r ON r.id = c.registration_id
                            JOIN public.source_bindings s ON s.id = c.source_id
                            WHERE c.id = k.provider_connection FOR SHARE OF c, r, s NOWAIT;
                    ELSE
                        SELECT c.registration_id, c.participant_id, c.source_id,
                            (s.kind = 'server-worker' AND s.repository_kind = r.configuration::jsonb->>'provider'
                                AND (r.configuration::jsonb->>'id')::uuid = r.id)
                            INTO actual_provider_registration, actual_participant, actual_source, actual_provider_source_valid
                            FROM public.provider_connections c JOIN public.provider_registrations r ON r.id = c.registration_id
                            JOIN public.source_bindings s ON s.id = c.source_id
                            WHERE c.id = k.provider_connection;
                    END IF;
                    IF FOUND AND ((actual_provider_registration, actual_participant, actual_source) IS DISTINCT FROM
                        (k.provider_registration, k.participant, k.source) OR actual_provider_source_valid IS NOT TRUE)
                        THEN RETURN 'invalid'; END IF;
                ELSIF k.kind = 9 THEN
                    IF finalizing THEN
                        PERFORM 1 FROM public.inference_route_registrations WHERE id = k.inference_route FOR SHARE NOWAIT;
                    ELSE
                        PERFORM 1 FROM public.inference_route_registrations WHERE id = k.inference_route;
                    END IF;
                ELSIF k.kind = 10 THEN
                    IF finalizing THEN
                        SELECT c.group_id, r.id INTO actual_team, actual_inference_route
                        FROM public.inference_connections c JOIN public.inference_route_registrations r
                            ON r.route_id COLLATE "C" = c.route_id COLLATE "C"
                        WHERE c.id = k.inference_connection FOR SHARE OF c, r NOWAIT;
                    ELSE
                        SELECT c.group_id, r.id INTO actual_team, actual_inference_route
                        FROM public.inference_connections c JOIN public.inference_route_registrations r
                            ON r.route_id COLLATE "C" = c.route_id COLLATE "C"
                        WHERE c.id = k.inference_connection;
                    END IF;
                    IF FOUND AND (actual_team, actual_inference_route) IS DISTINCT FROM (k.team, k.inference_route)
                        THEN RETURN 'invalid'; END IF;
                ELSE
                    IF finalizing THEN
                        SELECT group_id, study_id, participant_id, source_binding_id, owner_id, purpose INTO actual_artifact
                            FROM public.stored_artifacts WHERE id = k.artifact FOR SHARE NOWAIT;
                    ELSE
                        SELECT group_id, study_id, participant_id, source_binding_id, owner_id, purpose INTO actual_artifact
                            FROM public.stored_artifacts WHERE id = k.artifact;
                    END IF;
                    IF FOUND AND ((actual_artifact.group_id, actual_artifact.study_id, actual_artifact.participant_id,
                        actual_artifact.source_binding_id) IS DISTINCT FROM (k.team, k.study, k.participant, k.source)
                        OR (k.source IS NOT NULL AND (actual_artifact.purpose <> 'recording' OR actual_artifact.owner_id <> k.participant))
                        OR (k.study IS NOT NULL AND actual_artifact.purpose NOT IN ('consent', 'publication', 'taskResponse')))
                        THEN RETURN 'invalid'; END IF;
                    IF FOUND AND k.study IS NOT NULL THEN
                        IF actual_artifact.purpose = 'publication' THEN
                            IF actual_artifact.owner_id IS DISTINCT FROM k.study THEN RETURN 'invalid'; END IF;
                        ELSE
                            IF finalizing THEN
                                PERFORM 1 FROM public.enrollments e JOIN public.studies s ON s.id = e.study_id
                                    WHERE e.id = actual_artifact.owner_id AND e.study_id = k.study AND s.group_id = k.team
                                    FOR SHARE OF e NOWAIT;
                            ELSE
                                PERFORM 1 FROM public.enrollments e JOIN public.studies s ON s.id = e.study_id
                                    WHERE e.id = actual_artifact.owner_id AND e.study_id = k.study AND s.group_id = k.team;
                            END IF;
                            IF NOT FOUND THEN RETURN 'invalid'; END IF;
                        END IF;
                    END IF;
                END IF;
                IF NOT FOUND THEN
                    -- New owner scopes require an independently present identity until their retirement replay is implemented.
                    IF extended THEN RETURN 'missing'; END IF;
                    missing := true;
                    -- A restriction may intentionally delete a scope it holds exclusively.
                    IF action = 'decide_deleted' AND NOT k.writing THEN RETURN 'missing'; END IF;
                END IF;
            END LOOP;
            IF action IN ('claim_missing', 'decide_missing', 'decide_deleted') THEN
                IF NOT missing THEN RETURN 'invalid'; END IF;
            ELSIF missing THEN
                RETURN 'missing';
            END IF;

            IF action = 'register' THEN
                INSERT INTO public.recovery_operations (operation_id, environment_id, generation, epoch, request, scopes)
                    VALUES (op, env, dataset, writer, payload, keys) ON CONFLICT DO NOTHING;
                IF NOT FOUND THEN RETURN 'mismatch'; END IF;
                INSERT INTO public.recovery_pending
                    SELECT op, kind, id, namespace, writing FROM (\(CreateRecoveryGates.scopeRows)) s;
            ELSIF action IN ('decide', 'decide_missing', 'decide_deleted') AND result_bytes IS NOT NULL THEN
                UPDATE public.recovery_operations SET outbox = result_bytes WHERE operation_id = op;
            ELSIF action NOT IN ('effect', 'finish_effect', 'plan', 'finish_plan', 'finish_register', 'claim', 'claim_missing') THEN
                RETURN 'invalid';
            END IF;
            RETURN 'ok';
        END;
        $$
        """
}
