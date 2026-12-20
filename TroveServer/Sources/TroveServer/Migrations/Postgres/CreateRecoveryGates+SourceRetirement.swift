// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT

import SQLKit


extension CreateRecoveryGates {
    static let sourceRetirementGuards: [SQLQueryString] = [
        """
        CREATE CONSTRAINT TRIGGER source_bindings_retirement_commit AFTER INSERT OR UPDATE ON public.source_bindings
        DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION public.trove_recovery_source_retirement_commit()
        """,
        "ALTER TABLE public.source_bindings ENABLE ALWAYS TRIGGER source_bindings_retirement_commit",
        """
        CREATE CONSTRAINT TRIGGER source_installations_retirement_commit AFTER INSERT OR UPDATE ON public.source_installations
        DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION public.trove_recovery_source_retirement_commit()
        """,
        "ALTER TABLE public.source_installations ENABLE ALWAYS TRIGGER source_installations_retirement_commit"
    ]

    /// A covered terminal transition and its journal decision commit together. The ordinary role cannot write the journal.
    /// Replay uses its sealed receipt in the fenced environment, never a standalone retirement audit.
    static let sourceRetirementCommit: SQLQueryString = """
        CREATE FUNCTION public.trove_recovery_source_retirement_commit() RETURNS trigger
        LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
        DECLARE
            env public.recovery_environment%ROWTYPE;
            source_row public.source_bindings%ROWTYPE;
            retired_registration uuid;
            retirement_target uuid;
            retirement_action text;
            source_birth bigint;
            installation_birth bigint := 0;
            effective bigint;
        BEGIN
            IF NEW.revoked_at IS NULL THEN RETURN NEW; END IF;
            IF TG_OP = 'UPDATE' THEN
                IF OLD.revoked_at IS NOT NULL THEN RETURN NEW; END IF;
            END IF;
            IF TG_TABLE_NAME = 'source_bindings' THEN
                IF NEW.kind <> 'participant-app' THEN RETURN NEW; END IF;
                SELECT * INTO STRICT source_row FROM public.source_bindings WHERE id = NEW.id;
                retirement_target := source_row.id;
                retirement_action := 'source.revoked';
            ELSE
                SELECT * INTO STRICT source_row FROM public.source_bindings
                    WHERE id = NEW.source_id AND participant_id = NEW.participant_id AND kind = 'participant-app';
                retired_registration := NEW.registration_id;
                retirement_target := retired_registration;
                retirement_action := 'source.installation.revoked';
                installation_birth := (extract(epoch FROM NEW.created_at) * 1000000)::bigint;
            END IF;
            SELECT * INTO env FROM public.recovery_environment WHERE singleton FOR SHARE;
            IF NOT FOUND AND public.trove_recovery_inactive() THEN RETURN NEW; END IF;
            IF env.singleton IS DISTINCT FROM true OR TG_OP <> 'UPDATE'
                OR current_setting('transaction_isolation') <> 'read committed' THEN
                RAISE EXCEPTION 'Source retirement requires its recovery decision' USING ERRCODE = '23514';
            END IF;
            source_birth := (extract(epoch FROM source_row.created_at) * 1000000)::bigint;
            effective := (extract(epoch FROM NEW.revoked_at) * 1000000)::bigint;
            IF (
                WITH expected(participant, source, registration_id, writing, kind, id, namespace) AS (
                    SELECT source_row.participant_id, NULL::uuid, NULL::uuid, false, 3, source_row.participant_id, source_row.participant_id
                    UNION ALL SELECT source_row.participant_id, source_row.id, NULL::uuid,
                        retired_registration IS NULL, 4, source_row.id, source_row.id
                    UNION ALL SELECT source_row.participant_id, source_row.id, retired_registration,
                        true, 5, retired_registration, source_row.participant_id
                        WHERE retired_registration IS NOT NULL
                ), candidates AS MATERIALIZED (
                    SELECT o.*, convert_from(o.request, 'UTF8')::jsonb AS request_json,
                        convert_from(o.outbox, 'UTF8')::jsonb AS result_json
                    FROM public.recovery_operations o
                    WHERE (o.environment_id, o.generation) = (env.environment_id, env.generation)
                        AND o.xmin = pg_current_xact_id()::xid AND o.winner = o.reservation
                        AND o.outbox IS NOT NULL AND o.attempt_id IS NULL AND o.cleanup_dispatch_id IS NULL
                        AND o.retired_artifact_id IS NULL AND (
                            (env.active AND o.epoch = env.epoch AND NOT o.sealed AND EXISTS (
                                SELECT FROM public.recovery_pending p WHERE p.operation_id = o.operation_id AND p.writing
                                    AND (p.scope_kind, p.scope_id, p.scope_namespace) IN (SELECT kind, id, namespace FROM expected WHERE writing)
                            )) OR (NOT env.active AND o.epoch <= env.epoch AND o.sealed
                                AND NOT EXISTS (SELECT FROM public.recovery_pending p WHERE p.operation_id = o.operation_id))
                        )
                )
                SELECT count(*) FROM candidates o
                CROSS JOIN LATERAL (SELECT o.result_json #> '{outcome,sourceRetired,_0}' AS effect) r
                JOIN public.audit_events a ON (
                    (env.active AND a.id = (r.effect->>'auditID')::uuid)
                    OR (NOT env.active AND a.correlation_id = (r.effect->>'auditID')::uuid
                        AND a.actor_issuer = 'urn:trove:recovery' AND a.actor_subject = 'source-replay')
                )
                JOIN public.participants participant_owner ON participant_owner.id = source_row.participant_id
                WHERE (o.request_json->>'participantID')::uuid = source_row.participant_id
                    AND (o.request_json->>'sourceID')::uuid = source_row.id
                    AND (o.request_json->>'principalID')::uuid IS NOT NULL
                    AND o.request_json->>'repositoryKind' = source_row.repository_kind
                    AND (o.request_json->>'keyID')::uuid = source_row.key_id AND o.request_json->>'keyEpoch' = source_row.key_epoch
                    AND (o.request_json->>'sourceCreatedAtMicroseconds')::bigint = source_birth
                    AND ((retired_registration IS NULL AND NOT (o.request_json ? 'installation')) OR (retired_registration IS NOT NULL
                        AND (o.request_json #>> '{installation,registrationID}')::uuid = retired_registration
                        AND (o.request_json #>> '{installation,createdAtMicroseconds}')::bigint = installation_birth))
                    AND jsonb_array_length(o.scopes) = (SELECT count(*) FROM expected)
                    AND NOT EXISTS (
                        SELECT participant, source, registration_id, writing, NULL::uuid, NULL::uuid, NULL::uuid, NULL::uuid FROM expected
                        EXCEPT SELECT k.participant, k.source, k.registration, k.writing, k.team, k.study, k.enrollment, k.artifact
                        FROM jsonb_to_recordset(o.scopes) k(participant uuid, source uuid, registration uuid, writing boolean,
                            team uuid, study uuid, enrollment uuid, artifact uuid)
                    )
                    AND (NOT env.active OR (
                        (SELECT count(*) FROM public.recovery_pending p WHERE p.operation_id = o.operation_id) = (SELECT count(*) FROM expected)
                        AND NOT EXISTS (
                            SELECT FROM expected x WHERE NOT EXISTS (
                                SELECT FROM public.recovery_pending p JOIN public.recovery_scopes s USING (scope_kind, scope_id, scope_namespace)
                                WHERE p.operation_id = o.operation_id AND (p.scope_kind, p.scope_id, p.scope_namespace) = (x.kind, x.id, x.namespace)
                                    AND p.writing = x.writing AND s.participant_id = x.participant
                                    AND s.source_id IS NOT DISTINCT FROM CASE WHEN x.kind = 5 THEN x.source END
                            )
                        )
                    ))
                    AND o.result_json->>'schemaVersion' = '1' AND (o.result_json->>'operationID')::uuid = o.operation_id
                    AND (o.result_json->>'sequence')::bigint = o.candidate AND o.result_json->>'reservationDigest' = encode(o.reservation, 'base64')
                    AND (o.result_json #>> '{binding,environmentID}')::uuid = o.environment_id
                    AND (o.result_json #>> '{binding,datasetGeneration}')::uuid = o.generation
                    AND (o.result_json #>> '{binding,writerEpoch}')::bigint = o.epoch
                    AND (r.effect->>'effectiveAtMicroseconds')::bigint = effective
                    AND a.action = retirement_action AND a.scope_kind = 'participant_source' AND a.outcome = 'succeeded'
                    AND a.participant_id = source_row.participant_id AND a.source_binding_id = source_row.id AND a.target_id = retirement_target
                    AND a.target_version = 'source-retirement.v1:' || (o.request_json->>'principalID')::uuid::text || ':'
                        || source_row.repository_kind || ':' || source_row.key_id::text || ':' || source_birth::text || ':'
                        || installation_birth::text || ':' || effective::text
                    AND (NOT env.active OR (a.actor_issuer = participant_owner.identity_provider_issuer
                        AND a.actor_subject = participant_owner.identity_provider_id))
                    AND (SELECT count(*) = 1 AND bool_and(c.target_id = source_row.id AND c.participant_id = source_row.participant_id
                        AND c.source_binding_id = source_row.id
                        AND c.scope_kind = 'participant_source' AND c.target_version IS NULL AND c.outcome = 'succeeded'
                        AND c.actor_issuer = participant_owner.identity_provider_issuer
                        AND c.actor_subject = participant_owner.identity_provider_id)
                        FROM public.audit_events c WHERE c.action = 'source.registered'
                            AND (c.target_id = source_row.id OR c.source_binding_id = source_row.id))
                    AND (retired_registration IS NULL OR (SELECT count(*) = 1 AND bool_and(c.participant_id = source_row.participant_id
                        AND c.source_binding_id = source_row.id
                        AND c.scope_kind = 'participant_source' AND c.target_version IS NULL AND c.outcome = 'succeeded'
                        AND c.actor_issuer = participant_owner.identity_provider_issuer
                        AND c.actor_subject = participant_owner.identity_provider_id) FROM public.audit_events c
                        WHERE c.action = 'source.installation.registered' AND c.target_id = retired_registration
                            AND (c.participant_id = source_row.participant_id OR c.source_binding_id = source_row.id)))
            ) <> 1 THEN RAISE EXCEPTION 'Source retirement requires its recovery decision' USING ERRCODE = '23514'; END IF;
            RETURN NEW;
        END;
        $$
        """
}
