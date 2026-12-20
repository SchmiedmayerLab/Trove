-- SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
-- SPDX-License-Identifier: MIT

DO $install$
BEGIN
GRANT USAGE ON SCHEMA public TO trove_task_finalization_worker_draft, trove_task_finalization_owner_draft;
GRANT EXECUTE ON FUNCTION public.trove_require_task_observation_receipt(uuid,uuid,bigint,text)
    TO trove_task_finalization_owner_draft;

GRANT SELECT (id) ON public.participants TO trove_task_finalization_owner_draft;
GRANT SELECT (id, participant_id, study_id, withdrawn_at) ON public.enrollments TO trove_task_finalization_owner_draft;
GRANT SELECT (id, group_id) ON public.studies TO trove_task_finalization_owner_draft;
GRANT SELECT (id, participant_id, kind, repository_kind, revoked_at, participant_identifier_system, participant_identifier_value)
    ON public.source_bindings TO trove_task_finalization_owner_draft;
GRANT SELECT (completion_id, task_id, enrollment_id, source_id, clinical_event_id)
    ON public.task_observation_derivations TO trove_task_finalization_owner_draft;
GRANT SELECT (enrollment_id, study_id, participant_id, source_id)
    ON public.task_observation_sources TO trove_task_finalization_owner_draft;
GRANT SELECT (id, task_id, session_id, response_artifact_id, version, receipt)
    ON public.task_completions TO trove_task_finalization_owner_draft;
GRANT SELECT (id, task_id, evidence) ON public.task_sessions TO trove_task_finalization_owner_draft;
GRANT SELECT (id, enrollment_id, publication_id) ON public.task_occurrences TO trove_task_finalization_owner_draft;
GRANT SELECT (id, study_id, revision, artifact_id) ON public.published_studies TO trove_task_finalization_owner_draft;
GRANT SELECT (id, owner_id, study_id, group_id, digest, state, purpose, byte_count)
    ON public.stored_artifacts TO trove_task_finalization_owner_draft;
GRANT SELECT (id, enrollment_id, revision, presentation_proof)
    ON public.enrollment_consents TO trove_task_finalization_owner_draft;
GRANT SELECT (event_id, source_id, kind) ON public.clinical_record_events TO trove_task_finalization_owner_draft;
GRANT SELECT (id, event_id, source_id, ordinal, full_url, resource_type)
    ON public.clinical_event_nodes TO trove_task_finalization_owner_draft;
GRANT SELECT (target_id, action, outcome, scope_kind, participant_id, source_binding_id, study_id, group_id, target_version)
    ON public.audit_events TO trove_task_finalization_owner_draft;
GRANT SELECT (node_id, event_id, source_id) ON public.clinical_point_facts TO trove_task_finalization_owner_draft;
GRANT SELECT (id, node_id, event_id, source_id, enrollment_id, participant_id, study_id, publication_id, consent_id, revision)
    ON public.study_data_grants TO trove_task_finalization_owner_draft;

-- PostgreSQL requires UPDATE on at least one column for SELECT FOR UPDATE/SHARE.
-- The fixed definer code only takes locks on these five tables.
GRANT UPDATE (id) ON public.participants, public.enrollments, public.studies, public.source_bindings, public.stored_artifacts
    TO trove_task_finalization_owner_draft;
GRANT UPDATE (clinical_event_id) ON public.task_observation_derivations TO trove_task_finalization_owner_draft;
GRANT INSERT (id, source_id, identifier_system, identifier_value, raw_bytes, raw_sha256, validator_identity, target_intent, received_at, node_count)
    ON public.clinical_events TO trove_task_finalization_owner_draft;

LOCK TABLE public.clinical_events, public.task_observation_derivations,
    public.clinical_source_records, public.clinical_record_events, public.clinical_output_bindings,
    public.clinical_event_nodes, public.clinical_point_facts, public.clinical_questionnaire_contexts,
    public.clinical_point_derivations, public.study_data_grants, public.audit_events IN ACCESS EXCLUSIVE MODE NOWAIT;

-- Keep the blanket child fence for all other surfaces. Permit these fixed writer rows through a
-- trigger predicate, leaving the existing native/provider guard function and foreign keys in place.
DECLARE
    child text;
BEGIN
    FOREACH child IN ARRAY ARRAY[
        'clinical_source_records', 'clinical_record_events', 'clinical_output_bindings', 'clinical_event_nodes',
        'clinical_point_facts', 'clinical_questionnaire_contexts', 'clinical_point_derivations', 'study_data_grants'
    ] LOOP
        EXECUTE pg_catalog.format('DROP TRIGGER task_observation_child_admission ON public.%I', child);
        EXECUTE pg_catalog.format(
            'CREATE TRIGGER task_observation_child_admission BEFORE INSERT ON public.%I FOR EACH ROW '
            'WHEN (current_user <> %L OR session_user <> %L) EXECUTE FUNCTION public.trove_guard_task_observation_child()',
            child, 'trove_task_finalization_owner_draft', 'trove_task_finalization_worker_draft'
        );
        EXECUTE pg_catalog.format('ALTER TABLE public.%I ENABLE ALWAYS TRIGGER task_observation_child_admission', child);
    END LOOP;
END;

CREATE FUNCTION public.trove_fence_task_observation_audit() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog AS $$
BEGIN
    IF current_user = 'trove_task_finalization_owner_draft' AND session_user = 'trove_task_finalization_worker_draft' THEN
        RETURN NEW;
    END IF;
    IF (NEW.action = 'clinical.event.accepted' AND (
        EXISTS (
            SELECT 1 FROM public.source_bindings s WHERE s.id = NEW.source_binding_id AND s.kind = 'task-response-worker'
        ) OR EXISTS (
            SELECT 1 FROM public.clinical_events h JOIN public.source_bindings s ON s.id = h.source_id
            WHERE h.id = NEW.target_id AND s.kind = 'task-response-worker'
        )
    )) OR (NEW.action = 'study.data.granted' AND EXISTS (
        SELECT 1 FROM public.study_data_grants g JOIN public.source_bindings s ON s.id = g.source_id
        WHERE g.id = NEW.target_id AND s.kind = 'task-response-worker'
    )) THEN RAISE EXCEPTION 'Task observation audit requires the bound writer' USING ERRCODE = '23514'; END IF;
    RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION public.trove_fence_task_observation_audit() FROM PUBLIC;
CREATE TRIGGER task_observation_audit_admission BEFORE INSERT ON public.audit_events FOR EACH ROW
WHEN (NEW.action IN ('clinical.event.accepted', 'study.data.granted'))
EXECUTE FUNCTION public.trove_fence_task_observation_audit();
ALTER TABLE public.audit_events ENABLE ALWAYS TRIGGER task_observation_audit_admission;

-- Use the same owner lock order for replay and fresh admission. Read the binding only after the locks.
CREATE FUNCTION public.trove_lock_task_observation_write_draft(wanted_completion uuid, wanted_source uuid)
RETURNS uuid LANGUAGE plpgsql SET search_path = pg_catalog AS $$
DECLARE
    owner record;
    bound uuid;
BEGIN
    IF pg_catalog.current_setting('transaction_isolation') <> 'read committed' THEN
        RAISE EXCEPTION 'Receipt finalization requires read committed' USING ERRCODE = '25000';
    END IF;
    SELECT e.id AS enrollment_id, e.participant_id, e.study_id INTO owner
    FROM public.task_observation_derivations d JOIN public.enrollments e ON e.id = d.enrollment_id
    WHERE d.completion_id = wanted_completion;
    PERFORM 1 FROM public.participants p WHERE p.id = owner.participant_id FOR UPDATE;
    IF FOUND THEN
        PERFORM 1 FROM public.enrollments e WHERE e.id = owner.enrollment_id AND e.participant_id = owner.participant_id
            AND e.study_id = owner.study_id AND e.withdrawn_at IS NULL FOR UPDATE;
    END IF;
    IF FOUND THEN
        PERFORM 1 FROM public.studies st WHERE st.id = owner.study_id FOR UPDATE;
    END IF;
    IF FOUND THEN
        PERFORM 1 FROM public.source_bindings s WHERE s.id = wanted_source AND s.participant_id = owner.participant_id
            AND s.kind = 'task-response-worker' AND s.repository_kind = 'questionnaire-response'
            AND s.revoked_at IS NULL FOR SHARE;
    END IF;
    IF FOUND THEN
        SELECT d.clinical_event_id INTO bound FROM public.task_observation_derivations d
        JOIN public.task_observation_sources scope ON scope.enrollment_id = d.enrollment_id
            AND scope.study_id = owner.study_id AND scope.participant_id = owner.participant_id AND scope.source_id = d.source_id
        WHERE d.completion_id = wanted_completion AND d.enrollment_id = owner.enrollment_id AND d.source_id = wanted_source
        FOR UPDATE OF d NOWAIT;
    END IF;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Receipt is outside finalization scope' USING ERRCODE = '23514';
    END IF;
    RETURN bound;
END;
$$;
REVOKE ALL ON FUNCTION public.trove_lock_task_observation_write_draft(uuid,uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.trove_lock_task_observation_write_draft(uuid,uuid) TO trove_task_finalization_owner_draft;

-- Foundation's default JSONEncoder stores Date as seconds since 2001-01-01 UTC.
-- Compare these numeric seconds directly against PostgreSQL instants in the same epoch.
CREATE FUNCTION public.trove_require_task_observation_policy_draft(wanted_completion uuid)
RETURNS void LANGUAGE plpgsql SET search_path = pg_catalog AS $$
DECLARE
    evidence record;
    lifecycle record;
    started numeric;
    accepted numeric;
    enrollment_end numeric;
    observed_now numeric := EXTRACT(EPOCH FROM pg_catalog.clock_timestamp()) - 978307200;
    timeline_valid boolean;
BEGIN
    SELECT d.enrollment_id, e.study_id, e.ends_at, e.current_revision, e.state_version,
        c.receipt::jsonb AS receipt, s.evidence::jsonb AS session
    INTO STRICT evidence
    FROM public.task_observation_derivations d JOIN public.enrollments e ON e.id = d.enrollment_id
    JOIN public.task_completions c ON c.id = d.completion_id AND c.task_id = d.task_id
    JOIN public.task_sessions s ON s.id = c.session_id AND s.task_id = c.task_id
    WHERE d.completion_id = wanted_completion;

    IF pg_catalog.jsonb_typeof(evidence.session -> 'startedAt') IS DISTINCT FROM 'number'
        OR pg_catalog.jsonb_typeof(evidence.receipt -> 'acceptedAt') IS DISTINCT FROM 'number'
    THEN RAISE EXCEPTION 'Stored task timestamps must use the receipt date format' USING ERRCODE = '23514'; END IF;
    started := (evidence.session ->> 'startedAt')::numeric;
    accepted := (evidence.receipt ->> 'acceptedAt')::numeric;

    SELECT l.data_collection_closed_at, l.archived_at INTO lifecycle
    FROM public.study_lifecycles l WHERE l.study_id = evidence.study_id FOR SHARE;
    enrollment_end := EXTRACT(EPOCH FROM evidence.ends_at) - 978307200;
    IF NOT FOUND OR lifecycle.archived_at IS NOT NULL OR started > accepted OR accepted > observed_now
        OR (evidence.ends_at IS NOT NULL AND NOT pg_catalog.isfinite(evidence.ends_at))
        OR (lifecycle.data_collection_closed_at IS NOT NULL AND NOT pg_catalog.isfinite(lifecycle.data_collection_closed_at))
        OR (lifecycle.data_collection_closed_at IS NOT NULL
            AND accepted >= EXTRACT(EPOCH FROM lifecycle.data_collection_closed_at) - 978307200)
        OR (enrollment_end IS NOT NULL AND accepted >= enrollment_end)
    THEN RAISE EXCEPTION 'Receipt refused by locked collection policy' USING ERRCODE = '23514'; END IF;

    WITH history AS (
        SELECT c.id, c.revision, c.accepted_enrollment_version,
            CASE WHEN pg_catalog.isfinite(c.created_at) THEN EXTRACT(EPOCH FROM c.created_at) - 978307200 END AS instant
        FROM public.enrollment_consents c WHERE c.enrollment_id = evidence.enrollment_id
        ORDER BY c.accepted_enrollment_version LIMIT 1025
    ), ordered AS (
        SELECT h.*, lag(h.instant) OVER w AS previous, lead(h.instant) OVER w AS cutoff,
            lag(h.revision) OVER w AS previous_revision, lag(h.accepted_enrollment_version) OVER w AS previous_version,
            lead(h.id) OVER w AS next_consent
        FROM history h WINDOW w AS (ORDER BY h.accepted_enrollment_version)
    )
    SELECT count(*) BETWEEN 1 AND 1024 AND bool_and(
        instant IS NOT NULL AND instant <= observed_now AND (enrollment_end IS NULL OR instant < enrollment_end)
        AND revision > 0 AND accepted_enrollment_version > 0
        AND (previous IS NULL OR instant >= previous)
        AND (previous_revision IS NULL OR revision > previous_revision)
        AND (previous_version IS NULL OR accepted_enrollment_version > previous_version)
    ) AND bool_or(next_consent IS NULL AND revision = evidence.current_revision AND accepted_enrollment_version <= evidence.state_version)
    AND bool_or(id = (evidence.receipt ->> 'consentId')::uuid AND instant <= started AND (cutoff IS NULL OR started < cutoff))
    INTO timeline_valid FROM ordered;
    IF timeline_valid IS DISTINCT FROM true THEN
        RAISE EXCEPTION 'Receipt lacks the consent in force at session start' USING ERRCODE = '23514';
    END IF;
END;
$$;
REVOKE ALL ON FUNCTION public.trove_require_task_observation_policy_draft(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.trove_require_task_observation_policy_draft(uuid) TO trove_task_finalization_owner_draft;

CREATE FUNCTION public.trove_write_task_observation_draft(
    completion uuid, source uuid, version bigint, receipt text,
    event uuid, event_system text, event_value text, bundle bytea, validator text, intent text,
    projection jsonb, audit_context jsonb
) RETURNS TABLE(event_id uuid, received_at timestamptz)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE
    authority record;
    bound uuid;
    headline_time timestamptz;
    bundle_entries jsonb;
    entry record;
    point record;
    context_entry jsonb;
    context_node uuid;
    record_row uuid := pg_catalog.gen_random_uuid();
    binding_row uuid;
    grant_row uuid;
    targets jsonb;
    observation_count integer;
    audit_issuer text := audit_context ->> 'actorIssuer';
    audit_subject text := audit_context ->> 'actorSubject';
    correlation uuid := (audit_context ->> 'correlationId')::uuid;
BEGIN
    IF current_user <> 'trove_task_finalization_owner_draft' OR session_user <> 'trove_task_finalization_worker_draft'
        OR NOT EXISTS (
            SELECT 1 FROM pg_catalog.pg_roles r WHERE r.rolname = current_user
                AND NOT (r.rolcanlogin OR r.rolsuper OR r.rolcreatedb OR r.rolcreaterole
                    OR r.rolreplication OR r.rolbypassrls OR r.rolinherit)
                AND NOT EXISTS (
                    SELECT 1 FROM pg_catalog.pg_auth_members m WHERE m.member = r.oid OR m.roleid = r.oid
                )
        )
    THEN RAISE EXCEPTION 'Receipt finalization requires the isolated worker' USING ERRCODE = '42501'; END IF;

    bound := public.trove_lock_task_observation_write_draft(completion, source);
    IF bound IS NOT NULL THEN
        SELECT h.received_at INTO headline_time
        FROM public.task_observation_derivations d
        JOIN public.task_completions c ON c.id = d.completion_id AND c.task_id = d.task_id
        JOIN public.clinical_events h ON h.id = d.clinical_event_id AND h.source_id = d.source_id
        WHERE d.completion_id = completion AND c.version = $3 AND d.source_id = source AND h.id = bound AND h.id = event
            AND pg_catalog.convert_to(c.receipt, 'UTF8') = pg_catalog.convert_to($4, 'UTF8')
            AND h.raw_bytes = bundle AND h.raw_sha256 = pg_catalog.encode(pg_catalog.sha256(bundle), 'hex')
            AND pg_catalog.convert_to(h.identifier_system, 'UTF8') = pg_catalog.convert_to(event_system, 'UTF8')
            AND pg_catalog.convert_to(h.identifier_value, 'UTF8') = pg_catalog.convert_to(event_value, 'UTF8')
            AND pg_catalog.convert_to(h.validator_identity, 'UTF8') = pg_catalog.convert_to(validator, 'UTF8')
            AND pg_catalog.convert_to(h.target_intent, 'UTF8') = pg_catalog.convert_to(intent, 'UTF8');
        IF NOT FOUND THEN
            RAISE EXCEPTION 'Bound task event does not match the receipt and event commitment' USING ERRCODE = '23514';
        END IF;
        RETURN QUERY SELECT bound, headline_time;
        RETURN;
    END IF;

    -- Internal SECURITY DEFINER call rechecks principal isolation, exact receipt, scope and owner locks,
    -- then inserts one header and binds it. The caller has no independent access to that entry point.
    PERFORM public.trove_bind_task_observation_header(
        completion, source, version, receipt, event, event_system, event_value, bundle, validator, intent
    );
    PERFORM public.trove_require_task_observation_policy_draft(completion);
    IF NOT EXISTS (
        SELECT 1 FROM public.source_bindings s
        JOIN public.source_identity_keys k ON k.source_id = s.id AND k.participant_id = s.participant_id
            AND k.key_id = s.key_id AND k.epoch = s.key_epoch AND k.identifier_root = s.identifier_root
            AND k.repository_system = s.identifier_root || '/repository' AND k.repository_value = s.repository_kind
        WHERE s.id = source
            AND (projection #>> '{keyContext,keyId}')::uuid = k.key_id
            AND projection #>> '{keyContext,epoch}' = k.epoch
            AND projection #>> '{keyContext,identifierRoot}' = k.identifier_root
            AND projection #>> '{keyContext,repositorySystem}' = k.repository_system
            AND projection #>> '{keyContext,repositoryValue}' = k.repository_value
    ) THEN RAISE EXCEPTION 'Prepared task key context no longer matches the bound source' USING ERRCODE = '23514'; END IF;
    SELECT d.enrollment_id, e.participant_id, e.study_id, st.group_id, t.publication_id, h.received_at,
        (c.receipt::jsonb ->> 'consentId')::uuid AS consent_id, (c.receipt::jsonb ->> 'revision')::integer AS revision
    INTO STRICT authority
    FROM public.task_observation_derivations d JOIN public.enrollments e ON e.id = d.enrollment_id
    JOIN public.studies st ON st.id = e.study_id
    JOIN public.task_occurrences t ON t.id = d.task_id AND t.enrollment_id = d.enrollment_id
    JOIN public.task_completions c ON c.id = d.completion_id AND c.task_id = d.task_id
    JOIN public.clinical_events h ON h.id = d.clinical_event_id AND h.source_id = d.source_id
    WHERE d.completion_id = completion AND d.source_id = source AND d.clinical_event_id = event;

    targets := intent::jsonb;
    bundle_entries := pg_catalog.convert_from(bundle, 'UTF8')::jsonb -> 'entry';
    SELECT count(*) INTO observation_count FROM pg_catalog.jsonb_array_elements(bundle_entries) b
        WHERE b #>> '{resource,resourceType}' = 'Observation';
    IF observation_count = 0 OR pg_catalog.jsonb_typeof(projection -> 'points') IS DISTINCT FROM 'array'
        OR pg_catalog.jsonb_array_length(projection -> 'points') <> observation_count
        OR pg_catalog.jsonb_typeof(targets) IS DISTINCT FROM 'array' OR pg_catalog.jsonb_array_length(targets) <> 1
        OR (targets -> 0 ->> 'consentId')::uuid IS DISTINCT FROM authority.consent_id
        OR pg_catalog.jsonb_typeof(targets -> 0 -> 'outputFullUrls') IS DISTINCT FROM 'array'
        OR pg_catalog.jsonb_array_length(targets -> 0 -> 'outputFullUrls') <> observation_count
        OR audit_issuer IS NULL OR audit_subject IS NULL OR correlation IS NULL
    THEN RAISE EXCEPTION 'Incomplete or out-of-scope task observation projection' USING ERRCODE = '23514'; END IF;

    SELECT b INTO STRICT context_entry FROM pg_catalog.jsonb_array_elements(bundle_entries) b
        WHERE b #>> '{resource,resourceType}' = 'QuestionnaireResponse';
    IF pg_catalog.jsonb_typeof(context_entry #> '{resource,identifier}') IS DISTINCT FROM 'object'
        OR pg_catalog.jsonb_typeof(context_entry #> '{resource,identifier,system}') IS DISTINCT FROM 'string'
        OR pg_catalog.jsonb_typeof(context_entry #> '{resource,identifier,value}') IS DISTINCT FROM 'string'
        OR nullif(projection ->> 'contextSystem', '') IS NULL OR nullif(projection ->> 'contextValue', '') IS NULL
        OR context_entry #>> '{resource,identifier,system}' IS DISTINCT FROM projection ->> 'contextSystem'
        OR context_entry #>> '{resource,identifier,value}' IS DISTINCT FROM projection ->> 'contextValue'
    THEN RAISE EXCEPTION 'Task projection has no exact R4 questionnaire Identifier' USING ERRCODE = '23514'; END IF;

    INSERT INTO public.clinical_source_records (id, source_id, identifier_system, identifier_value)
    VALUES (record_row, source, projection ->> 'recordSystem', projection ->> 'recordValue');
    INSERT INTO public.clinical_record_events (
        event_id, source_id, record_id, kind, writer_system, writer_value, writer_version, recorded_seconds, recorded_fraction
    ) VALUES (
        event, source, record_row, 'active', projection ->> 'writerSystem', projection ->> 'writerValue',
        projection ->> 'writerVersion', (projection ->> 'recordedSeconds')::bigint, projection ->> 'recordedFraction'
    );

    FOR entry IN SELECT b.item, b.ordinal - 1 AS ordinal FROM pg_catalog.jsonb_array_elements(bundle_entries) WITH ORDINALITY b(item, ordinal)
    LOOP
        INSERT INTO public.clinical_event_nodes (id, event_id, source_id, full_url, ordinal, resource_type)
        VALUES (pg_catalog.gen_random_uuid(), event, source, entry.item ->> 'fullUrl', entry.ordinal, entry.item #>> '{resource,resourceType}');
    END LOOP;
    SELECT n.id INTO STRICT context_node FROM public.clinical_event_nodes n
        WHERE n.event_id = event AND n.full_url = context_entry ->> 'fullUrl';
    INSERT INTO public.clinical_questionnaire_contexts (node_id, event_id, source_id, identifier_system, identifier_value)
    VALUES (context_node, event, source, projection ->> 'contextSystem', projection ->> 'contextValue');

    FOR point IN SELECT v.*, n.id AS node_id, b.item -> 'resource' AS resource
        FROM pg_catalog.jsonb_to_recordset(projection -> 'points') AS v(
            url text, profile text, identifier_system text, identifier_value text, code_system text, code text,
            effective_at timestamptz, effective_seconds bigint, effective_fraction text, value_kind text, quantity_value text,
            quantity_system text, quantity_code text, value_code_system text, value_code text
        )
        LEFT JOIN public.clinical_event_nodes n ON n.event_id = event AND n.full_url = v.url AND n.resource_type = 'Observation'
        LEFT JOIN LATERAL (SELECT i AS item FROM pg_catalog.jsonb_array_elements(bundle_entries) i WHERE i ->> 'fullUrl' = v.url) b ON true
    LOOP
        IF point.node_id IS NULL OR NOT (targets -> 0 -> 'outputFullUrls' ? point.url)
            OR NOT coalesce(point.resource #> '{meta,profile}' ? point.profile, false)
            OR NOT EXISTS (
                SELECT 1 FROM pg_catalog.jsonb_array_elements(point.resource -> 'identifier') i
                WHERE i ->> 'system' = point.identifier_system AND i ->> 'value' = point.identifier_value
            )
            OR NOT EXISTS (
                SELECT 1 FROM pg_catalog.jsonb_array_elements(point.resource #> '{code,coding}') i
                WHERE i ->> 'system' = point.code_system AND i ->> 'code' = point.code
            )
            OR point.value_kind IS NULL OR point.value_kind NOT IN ('quantity', 'coded', 'components')
            OR point.resource -> 'hasMember' IS NOT NULL
            OR pg_catalog.jsonb_array_length(point.resource -> 'derivedFrom') IS DISTINCT FROM 1
            OR (point.resource #>> '{derivedFrom,0,reference}' IS DISTINCT FROM context_entry ->> 'fullUrl'
                AND point.resource #>> '{derivedFrom,0,reference}' IS DISTINCT FROM
                    'QuestionnaireResponse/' || (context_entry #>> '{resource,id}'))
        THEN RAISE EXCEPTION 'Task point does not match its validated Bundle node' USING ERRCODE = '23514'; END IF;

        IF (point.value_kind = 'quantity' AND (
                (point.resource #>> '{valueQuantity,value}')::numeric IS DISTINCT FROM point.quantity_value::numeric
                OR point.resource #>> '{valueQuantity,system}' IS DISTINCT FROM point.quantity_system
                OR point.resource #>> '{valueQuantity,code}' IS DISTINCT FROM point.quantity_code
            )) OR (point.value_kind = 'coded' AND NOT EXISTS (
                SELECT 1 FROM pg_catalog.jsonb_array_elements(point.resource #> '{valueCodeableConcept,coding}') i
                WHERE i ->> 'system' = point.value_code_system AND i ->> 'code' = point.value_code
            )) OR (point.value_kind = 'components' AND pg_catalog.jsonb_typeof(point.resource -> 'component') IS DISTINCT FROM 'array')
        THEN RAISE EXCEPTION 'Task point value does not match its Bundle node' USING ERRCODE = '23514'; END IF;

        binding_row := pg_catalog.gen_random_uuid();
        INSERT INTO public.clinical_output_bindings (id, source_id, record_id, first_event_id, identifier_system, identifier_value)
        VALUES (binding_row, source, record_row, event, point.identifier_system, point.identifier_value);
        INSERT INTO public.clinical_point_facts (
            node_id, source_id, event_id, record_id, output_binding_id, profile, effective_at, effective_seconds, effective_fraction,
            value_kind, quantity_value, quantity_system, quantity_code, value_code_system, value_code, code_system, code
        ) VALUES (
            point.node_id, source, event, record_row, binding_row, point.profile, point.effective_at,
            point.effective_seconds, point.effective_fraction, point.value_kind, point.quantity_value,
            point.quantity_system, point.quantity_code, point.value_code_system, point.value_code, point.code_system, point.code
        );
        INSERT INTO public.clinical_point_derivations (node_id, ordinal, event_id, source_id, target_node_id)
        VALUES (point.node_id, 0, event, source, context_node);
        grant_row := pg_catalog.gen_random_uuid();
        INSERT INTO public.study_data_grants (
            id, node_id, event_id, source_id, participant_id, study_id, enrollment_id, consent_id, publication_id,
            revision, accepted_at, received_at
        ) VALUES (
            grant_row, point.node_id, event, source, authority.participant_id, authority.study_id, authority.enrollment_id,
            authority.consent_id, authority.publication_id, authority.revision, authority.received_at, authority.received_at
        );
        INSERT INTO public.audit_events (
            id, occurred_at, actor_issuer, actor_subject, action, scope_kind, study_id, group_id, target_id, target_version, outcome, correlation_id
        ) VALUES (
            pg_catalog.gen_random_uuid(), authority.received_at, audit_issuer, audit_subject, 'study.data.granted',
            'study', authority.study_id, authority.group_id, grant_row, authority.revision::text, 'succeeded', correlation
        );
    END LOOP;
    INSERT INTO public.audit_events (
        id, occurred_at, actor_issuer, actor_subject, action, scope_kind, participant_id, source_binding_id, target_id, outcome, correlation_id
    ) VALUES (
        pg_catalog.gen_random_uuid(), authority.received_at, audit_issuer, audit_subject, 'clinical.event.accepted',
        'participant_source', authority.participant_id, source, event, 'succeeded', correlation
    );
    RETURN QUERY SELECT event, authority.received_at;
END;
$$;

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
$$;
REVOKE ALL ON FUNCTION public.trove_require_task_observation_graph_draft() FROM PUBLIC;
ALTER FUNCTION public.trove_require_task_observation_graph_draft() OWNER TO trove_task_finalization_owner_draft;
CREATE CONSTRAINT TRIGGER task_observation_graph_custody AFTER INSERT ON public.clinical_events
DEFERRABLE INITIALLY DEFERRED FOR EACH ROW
WHEN (current_user = 'trove_task_finalization_owner_draft' AND session_user = 'trove_task_finalization_worker_draft')
EXECUTE FUNCTION public.trove_require_task_observation_graph_draft();
ALTER TABLE public.clinical_events ENABLE ALWAYS TRIGGER task_observation_graph_custody;

REVOKE ALL ON FUNCTION public.trove_write_task_observation_draft(uuid,uuid,bigint,text,uuid,text,text,bytea,text,text,jsonb,jsonb)
    FROM PUBLIC;
ALTER FUNCTION public.trove_write_task_observation_draft(uuid,uuid,bigint,text,uuid,text,text,bytea,text,text,jsonb,jsonb)
    OWNER TO trove_task_finalization_owner_draft;
REVOKE EXECUTE ON FUNCTION public.trove_bind_task_observation_header(uuid,uuid,bigint,text,uuid,text,text,bytea,text,text)
    FROM trove_task_finalization_worker_draft;
GRANT EXECUTE ON FUNCTION public.trove_write_task_observation_draft(uuid,uuid,bigint,text,uuid,text,text,bytea,text,text,jsonb,jsonb)
    TO trove_task_finalization_worker_draft;

GRANT SELECT (key_id, key_epoch, identifier_root) ON public.source_bindings TO trove_task_finalization_owner_draft;
GRANT SELECT (source_id, participant_id, key_id, epoch, identifier_root, repository_system, repository_value)
    ON public.source_identity_keys TO trove_task_finalization_owner_draft;
GRANT SELECT (ends_at, current_revision, state_version) ON public.enrollments TO trove_task_finalization_owner_draft;
GRANT SELECT (accepted_enrollment_version, created_at) ON public.enrollment_consents TO trove_task_finalization_owner_draft;
GRANT SELECT (study_id, data_collection_closed_at, archived_at) ON public.study_lifecycles TO trove_task_finalization_owner_draft;
GRANT UPDATE (study_id) ON public.study_lifecycles TO trove_task_finalization_owner_draft;

GRANT SELECT (id, source_id, received_at, identifier_system, identifier_value, raw_bytes, raw_sha256, validator_identity, target_intent)
    ON public.clinical_events TO trove_task_finalization_owner_draft;
GRANT INSERT (id, source_id, identifier_system, identifier_value)
    ON public.clinical_source_records TO trove_task_finalization_owner_draft;
GRANT INSERT (event_id, source_id, record_id, kind, writer_system, writer_value, writer_version, recorded_seconds, recorded_fraction)
    ON public.clinical_record_events TO trove_task_finalization_owner_draft;
GRANT INSERT (id, source_id, record_id, first_event_id, identifier_system, identifier_value)
    ON public.clinical_output_bindings TO trove_task_finalization_owner_draft;
GRANT INSERT (id, event_id, source_id, full_url, ordinal, resource_type)
    ON public.clinical_event_nodes TO trove_task_finalization_owner_draft;
GRANT INSERT (node_id, event_id, source_id, identifier_system, identifier_value)
    ON public.clinical_questionnaire_contexts TO trove_task_finalization_owner_draft;
GRANT SELECT (node_id, event_id, source_id) ON public.clinical_questionnaire_contexts TO trove_task_finalization_owner_draft;
GRANT SELECT (node_id, event_id, source_id, ordinal, target_node_id)
    ON public.clinical_point_derivations TO trove_task_finalization_owner_draft;
GRANT INSERT (node_id, ordinal, event_id, source_id, target_node_id)
    ON public.clinical_point_derivations TO trove_task_finalization_owner_draft;
GRANT INSERT (node_id, source_id, event_id, record_id, output_binding_id, profile, effective_at, effective_seconds, effective_fraction,
    value_kind, quantity_value, quantity_system, quantity_code, value_code_system, value_code, code_system, code)
    ON public.clinical_point_facts TO trove_task_finalization_owner_draft;
GRANT INSERT (id, node_id, event_id, source_id, participant_id, study_id, enrollment_id, consent_id, publication_id,
    revision, accepted_at, received_at) ON public.study_data_grants TO trove_task_finalization_owner_draft;
GRANT INSERT (id, occurred_at, actor_issuer, actor_subject, action, scope_kind, study_id, group_id, participant_id,
    source_binding_id, target_id, target_version, outcome, correlation_id) ON public.audit_events TO trove_task_finalization_owner_draft;

EXECUTE pg_catalog.format('GRANT CONNECT ON DATABASE %I TO trove_task_finalization_worker_draft', pg_catalog.current_database());
REVOKE ALL ON FUNCTION public.trove_guard_task_observation_derivation(), public.trove_guard_clinical_event_source_admission()
    FROM PUBLIC;

CREATE FUNCTION public.trove_check_task_observation_finalization() RETURNS boolean
LANGUAGE sql STABLE SECURITY INVOKER SET search_path = pg_catalog AS $attestation$
    WITH principals AS (
        SELECT
            (SELECT oid FROM pg_roles WHERE rolname = 'trove_task_finalization_worker_draft') AS worker,
            (SELECT oid FROM pg_roles WHERE rolname = 'trove_task_finalization_owner_draft') AS definer
    ), predicates AS (
        SELECT '((CURRENT_USER = ''trove_task_finalization_owner_draft''::name) AND '
            || '(SESSION_USER = ''trove_task_finalization_worker_draft''::name))' AS worker,
            '((CURRENT_USER <> ''trove_task_finalization_owner_draft''::name) OR '
            || '(SESSION_USER <> ''trove_task_finalization_worker_draft''::name))' AS other,
            '(new.action = ANY (ARRAY[''clinical.event.accepted''::text, ''study.data.granted''::text]))' AS audit
    ), expected_triggers AS (
        SELECT relation, name, kind, routine, deferred, predicate FROM predicates CROSS JOIN LATERAL (VALUES
            ('clinical_events', 'clinical_event_source_admission', 7, 'trove_guard_clinical_event_source_admission', false, other),
            ('task_observation_sources', 'task_observation_source_insert', 7, 'trove_guard_task_observation_derivation', false, NULL),
            ('task_observation_sources', 'task_observation_source_no_mutation', 58, 'trove_guard_task_observation_derivation', false, NULL),
            ('task_observation_derivations', 'task_observation_derivation_no_removal', 42, 'trove_guard_task_observation_derivation', false, NULL),
            ('task_observation_derivations', 'task_observation_derivation_transition', 23, 'trove_guard_task_observation_derivation', false, other),
            ('task_observation_derivations', 'task_observation_header_binding', 23, 'trove_guard_task_observation_header_binding', false, worker),
            ('clinical_events', 'task_observation_header_custody', 5, 'trove_require_task_observation_header_custody', true, worker),
            ('clinical_events', 'task_observation_graph_custody', 5, 'trove_require_task_observation_graph_draft', true, worker),
            ('audit_events', 'task_observation_audit_admission', 7, 'trove_fence_task_observation_audit', false, audit)
        ) t(relation, name, kind, routine, deferred, predicate)
        UNION ALL
        SELECT relation, 'task_observation_child_admission', 7, 'trove_guard_task_observation_child', false,
            CASE WHEN bypass THEN other END
        FROM predicates CROSS JOIN (VALUES
            ('clinical_source_records', true), ('clinical_record_events', true), ('clinical_output_bindings', true),
            ('clinical_event_nodes', true), ('clinical_point_facts', true), ('clinical_questionnaire_contexts', true),
            ('clinical_point_derivations', true), ('study_data_grants', true),
            ('clinical_output_dependencies', false), ('clinical_event_representations', false),
            ('clinical_attribution_commands', false), ('clinical_record_retractions', false),
            ('clinical_retraction_reversals', false), ('clinical_recording_attachments', false)
        ) t(relation, bypass)
    ), expected_routines AS (
        SELECT to_regprocedure('public.' || signature) AS oid, definer_owned, callable_by_definer, callable_by_worker,
            validator, body_sha256
        FROM (VALUES
            ('trove_write_task_observation_draft(uuid,uuid,bigint,text,uuid,text,text,bytea,text,text,jsonb,jsonb)', true, false, true, false, '07283c3f2e4c8dac40d43c51366d9b70966a8c0941f37e11d118a927a2b67957'),
            ('trove_bind_task_observation_header(uuid,uuid,bigint,text,uuid,text,text,bytea,text,text)', true, false, false, false, '16f416932098c7f4566138fdbf666a339b21842b25adb0d730fa6fa2c2b2c1b3'),
            ('trove_require_task_observation_header_custody()', true, false, false, false, '37457f357cc9aa076cb606a7c3b766fe65f85c3e1e8d1cba1779e9f1970ecd0f'),
            ('trove_require_task_observation_graph_draft()', true, false, false, false, 'a58eb77d7e685e116d957ae0bf38be82969b2b7b5c94b4c02ed4152e975e1214'),
            ('trove_guard_task_observation_header_binding()', false, false, false, false, '8dddad449b77d9ac302ab46b2dec2739242e9651f4e4dbbae199cd7f8a22f822'),
            ('trove_fence_task_observation_audit()', false, false, false, false, '708402fbf066773f629c45ef9bded25641e6953ce3f52e4f15f16c2cc2799fa9'),
            ('trove_guard_task_observation_child()', false, false, false, false, '664a1d75b144abb7e9ec6f180941734cc4be2b5843a5b44899d18962a4cc97e2'),
            ('trove_guard_task_observation_derivation()', false, false, false, false, '00b8f5e59d50097e4d541c36fea41f46e81609d9a7e906aa72987ea088016806'),
            ('trove_guard_clinical_event_source_admission()', false, false, false, false, '845b3f15a50b0ca99bdeff3031133f9b351c44db1b4c6fbe3a5e3c7691acd856'),
            ('trove_require_task_observation_receipt(uuid,uuid,bigint,text)', false, true, false, false, '8315dc393d6b180af26685592e58a3112a6ebdfdd30259fe776baac7ae745faf'),
            ('trove_lock_task_observation_write_draft(uuid,uuid)', false, true, false, false, '31a7c07a14924f336466ce4f6b9bf3a7f3b2496c3190f4f239beb559402f769d'),
            ('trove_require_task_observation_policy_draft(uuid)', false, true, false, false, 'e13e25a926b05e2f891051421e09c6719e465354e7e94e08e0b796ecaaca6000'),
            ('trove_check_task_observation_finalization()', false, false, true, true, NULL)
        ) r(signature, definer_owned, callable_by_definer, callable_by_worker, validator, body_sha256)
    ), expected_columns AS (
        SELECT to_regclass('public.' || relation) AS relation, privilege, unnest(columns) AS column_name
        FROM (VALUES
        ('audit_events', 'INSERT', '{   source_binding_id,action,actor_issuer,actor_subject,correlation_id,group_id,id,occurred_at,outcome,participant_id,scope_kind,study_id,target_id,target_version}'::text[]),
        ('audit_events', 'SELECT', '{action,group_id,outcome,participant_id,scope_kind,source_binding_id,study_id,target_id,target_version}'::text[]),
        ('clinical_event_nodes', 'INSERT', '{event_id,full_url,id,ordinal,resource_type,source_id}'::text[]),
        ('clinical_event_nodes', 'SELECT', '{event_id,full_url,id,ordinal,resource_type,source_id}'::text[]),
        ('clinical_events', 'INSERT', '{id,identifier_system,identifier_value,node_count,raw_bytes,raw_sha256,received_at,source_id,target_intent,validator_identity}'::text[]),
        ('clinical_events', 'SELECT', '{id,identifier_system,identifier_value,raw_bytes,raw_sha256,received_at,source_id,target_intent,validator_identity}'::text[]),
        ('clinical_output_bindings', 'INSERT', '{first_event_id,id,identifier_system,identifier_value,record_id,source_id}'::text[]),
        ('clinical_point_derivations', 'INSERT', '{event_id,node_id,ordinal,source_id,target_node_id}'::text[]),
        ('clinical_point_derivations', 'SELECT', '{event_id,node_id,ordinal,source_id,target_node_id}'::text[]),
        ('clinical_point_facts', 'INSERT', '{   value_kind,code,code_system,effective_at,effective_fraction,effective_seconds,event_id,node_id,output_binding_id,profile,quantity_code,quantity_system,quantity_value,record_id,source_id,value_code,value_code_system}'::text[]),
        ('clinical_point_facts', 'SELECT', '{event_id,node_id,source_id}'::text[]),
        ('clinical_questionnaire_contexts', 'INSERT', '{event_id,identifier_system,identifier_value,node_id,source_id}'::text[]),
        ('clinical_questionnaire_contexts', 'SELECT', '{event_id,node_id,source_id}'::text[]),
        ('clinical_record_events', 'INSERT', '{event_id,kind,record_id,recorded_fraction,recorded_seconds,source_id,writer_system,writer_value,writer_version}'::text[]),
        ('clinical_record_events', 'SELECT', '{event_id,kind,source_id}'::text[]),
        ('clinical_source_records', 'INSERT', '{id,identifier_system,identifier_value,source_id}'::text[]),
        ('enrollment_consents', 'SELECT', '{accepted_enrollment_version,created_at,enrollment_id,id,presentation_proof,revision}'::text[]),
        ('enrollments', 'SELECT', '{current_revision,ends_at,id,participant_id,state_version,study_id,withdrawn_at}'::text[]),
        ('enrollments', 'UPDATE', '{id}'::text[]),
        ('participants', 'SELECT', '{id}'::text[]),
        ('participants', 'UPDATE', '{id}'::text[]),
        ('published_studies', 'SELECT', '{artifact_id,id,revision,study_id}'::text[]),
        ('source_bindings', 'SELECT', '{id,identifier_root,key_epoch,key_id,kind,participant_id,participant_identifier_system,participant_identifier_value,repository_kind,revoked_at}'::text[]),
        ('source_bindings', 'UPDATE', '{id}'::text[]),
        ('source_identity_keys', 'SELECT', '{epoch,identifier_root,key_id,participant_id,repository_system,repository_value,source_id}'::text[]),
        ('stored_artifacts', 'SELECT', '{byte_count,digest,group_id,id,owner_id,purpose,state,study_id}'::text[]),
        ('stored_artifacts', 'UPDATE', '{id}'::text[]),
        ('studies', 'SELECT', '{group_id,id}'::text[]),
        ('studies', 'UPDATE', '{id}'::text[]),
        ('study_data_grants', 'INSERT', '{   revision,accepted_at,consent_id,enrollment_id,event_id,id,node_id,participant_id,publication_id,received_at,source_id,study_id}'::text[]),
        ('study_data_grants', 'SELECT', '{consent_id,enrollment_id,event_id,id,node_id,participant_id,publication_id,revision,source_id,study_id}'::text[]),
        ('study_lifecycles', 'SELECT', '{archived_at,data_collection_closed_at,study_id}'::text[]),
        ('study_lifecycles', 'UPDATE', '{study_id}'::text[]),
        ('task_completions', 'SELECT', '{id,receipt,response_artifact_id,session_id,task_id,version}'::text[]),
        ('task_observation_derivations', 'SELECT', '{clinical_event_id,completion_id,enrollment_id,source_id,task_id}'::text[]),
        ('task_observation_derivations', 'UPDATE', '{clinical_event_id}'::text[]),
        ('task_observation_sources', 'SELECT', '{enrollment_id,participant_id,source_id,study_id}'::text[]),
        ('task_occurrences', 'SELECT', '{enrollment_id,id,publication_id}'::text[]),
        ('task_sessions', 'SELECT', '{evidence,id,task_id}'::text[])
        ) c(relation, privilege, columns)
    ), user_relations AS (
        SELECT c.oid, c.relowner, c.relkind, EXISTS (
            SELECT 1 FROM pg_depend d JOIN pg_extension e ON e.oid = d.refobjid
            WHERE d.classid = 'pg_class'::regclass AND d.objid = c.oid AND d.objsubid = 0
                AND d.refclassid = 'pg_extension'::regclass AND d.deptype = 'e' AND e.extname = 'timescaledb'
        ) AS timescale_catalog
        FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
        WHERE n.nspname !~ '^pg_' AND n.nspname <> 'information_schema'
            AND c.relkind IN ('r', 'p', 'v', 'm', 'f', 'S')
    ), definer_columns AS (
        SELECT a.attrelid AS relation, p.privilege, a.attname::text AS column_name
        FROM pg_attribute a JOIN user_relations r ON r.oid = a.attrelid
        CROSS JOIN principals CROSS JOIN (VALUES ('SELECT'), ('INSERT'), ('UPDATE')) p(privilege)
        WHERE r.relkind <> 'S' AND a.attnum > 0 AND NOT a.attisdropped
            AND (NOT r.timescale_catalog OR p.privilege <> 'SELECT')
            AND has_column_privilege(definer, a.attrelid, a.attnum, p.privilege)
    )
    SELECT
        (SELECT count(*) FROM pg_roles r
            WHERE r.oid IN (p.worker, p.definer) AND r.rolcanlogin = (r.oid = p.worker)
                AND NOT (r.rolinherit OR r.rolsuper OR r.rolcreatedb OR r.rolcreaterole OR r.rolreplication OR r.rolbypassrls)
                AND NOT has_database_privilege(r.oid, current_database(), 'CREATE,TEMPORARY')
                AND NOT EXISTS (SELECT 1 FROM pg_auth_members m WHERE r.oid IN (m.member, m.roleid))) = 2
        AND has_database_privilege(p.worker, current_database(), 'CONNECT')
        AND has_schema_privilege(p.worker, 'public', 'USAGE')
        AND has_schema_privilege(p.definer, 'public', 'USAGE')
        AND NOT EXISTS (
            SELECT 1 FROM pg_namespace n WHERE n.nspname !~ '^pg_' AND n.nspname <> 'information_schema'
                AND (n.nspowner IN (p.worker, p.definer)
                    OR has_schema_privilege(p.worker, n.oid, 'CREATE') OR has_schema_privilege(p.definer, n.oid, 'CREATE'))
        )
        AND NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid = 'public.task_observation_derivations'::regclass
            AND conname = 'task_observation_finalization_closed')
        AND NOT EXISTS (
            SELECT 1 FROM expected_triggers e WHERE NOT EXISTS (
                SELECT 1 FROM pg_trigger t
                WHERE t.tgrelid = to_regclass('public.' || e.relation)
                    AND t.tgname = e.name AND t.tgtype = e.kind AND t.tgenabled = 'A' AND NOT t.tgisinternal
                    AND t.tgfoid = to_regprocedure('public.' || e.routine || '()')
                    AND t.tgdeferrable = e.deferred AND t.tginitdeferred = e.deferred
                    AND (t.tgconstraint <> 0) = e.deferred AND t.tgnargs = 0 AND t.tgattr::text = ''
                    AND CASE WHEN e.predicate IS NULL THEN t.tgqual IS NULL ELSE
                        split_part(split_part(pg_get_triggerdef(t.oid), ' WHEN (', 2), ') EXECUTE FUNCTION ', 1) = e.predicate
                    END
            )
        )
        AND NOT EXISTS (
            SELECT 1 FROM expected_routines e LEFT JOIN pg_proc f ON f.oid = e.oid
            WHERE f.oid IS NULL OR f.prosecdef <> e.definer_owned OR (f.proowner = p.definer) <> e.definer_owned
                OR f.proconfig IS DISTINCT FROM ARRAY['search_path=pg_catalog']
                OR (NOT e.validator AND (f.prokind <> 'f' OR f.provolatile <> 'v' OR f.proisstrict
                    OR f.proparallel <> 'u' OR f.prolang <> (SELECT oid FROM pg_language WHERE lanname = 'plpgsql')
                    OR encode(sha256(convert_to(f.prosrc, 'UTF8')), 'hex') IS DISTINCT FROM e.body_sha256))
                OR has_function_privilege(p.worker, f.oid, 'EXECUTE') <> e.callable_by_worker
                OR has_function_privilege(p.definer, f.oid, 'EXECUTE') <> (e.definer_owned OR e.callable_by_definer)
                OR EXISTS (
                    SELECT 1 FROM aclexplode(coalesce(f.proacl, acldefault('f', f.proowner))) a
                    WHERE a.grantee = 0 OR (a.grantee <> f.proowner AND (
                        a.is_grantable OR (NOT e.validator
                            AND NOT (e.callable_by_definer AND a.grantee = p.definer)
                            AND NOT (e.callable_by_worker AND a.grantee = p.worker))
                    ))
                )
        )
        AND NOT EXISTS (
            SELECT 1 FROM pg_proc f JOIN pg_namespace n ON n.oid = f.pronamespace
            WHERE n.nspname !~ '^pg_' AND n.nspname <> 'information_schema'
                AND NOT EXISTS (SELECT 1 FROM expected_routines e WHERE e.oid = f.oid)
                AND (f.proowner IN (p.worker, p.definer)
                    OR (f.prosecdef AND (has_function_privilege(p.worker, f.oid, 'EXECUTE')
                        OR has_function_privilege(p.definer, f.oid, 'EXECUTE'))))
        )
        AND NOT EXISTS (
            SELECT 1 FROM user_relations r WHERE r.relowner IN (p.worker, p.definer) OR CASE WHEN r.relkind = 'S' THEN
                has_sequence_privilege(p.worker, r.oid, 'USAGE,UPDATE,SELECT WITH GRANT OPTION')
                OR has_sequence_privilege(p.definer, r.oid, 'USAGE,UPDATE,SELECT WITH GRANT OPTION')
                OR (NOT r.timescale_catalog AND (
                    has_sequence_privilege(p.worker, r.oid, 'SELECT') OR has_sequence_privilege(p.definer, r.oid, 'SELECT')
                ))
            ELSE
                has_table_privilege(p.worker, r.oid, 'INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER,MAINTAIN')
                OR has_any_column_privilege(p.worker, r.oid, 'INSERT,UPDATE,REFERENCES,SELECT WITH GRANT OPTION')
                OR (NOT r.timescale_catalog AND has_any_column_privilege(p.worker, r.oid, 'SELECT'))
                OR has_table_privilege(p.definer, r.oid, 'INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER,MAINTAIN')
                OR (NOT r.timescale_catalog AND has_table_privilege(p.definer, r.oid, 'SELECT'))
                OR has_any_column_privilege(p.definer, r.oid,
                    'REFERENCES,SELECT WITH GRANT OPTION,INSERT WITH GRANT OPTION,UPDATE WITH GRANT OPTION')
            END
        )
        -- TimescaleDB grants PUBLIC read access to its own installed metadata, including sequence values.
        -- The exception does not cover explicit grants, mutation, or any application relation.
        AND NOT EXISTS (
            SELECT 1 FROM user_relations r JOIN pg_class c ON c.oid = r.oid
            CROSS JOIN LATERAL aclexplode(c.relacl) a
            WHERE r.timescale_catalog AND a.grantee IN (p.worker, p.definer)
        )
        AND NOT EXISTS (
            SELECT 1 FROM user_relations r JOIN pg_attribute c ON c.attrelid = r.oid
            CROSS JOIN LATERAL aclexplode(c.attacl) a
            WHERE r.timescale_catalog AND a.grantee IN (p.worker, p.definer)
        )
        AND NOT EXISTS (SELECT * FROM definer_columns EXCEPT SELECT * FROM expected_columns)
        AND NOT EXISTS (SELECT * FROM expected_columns EXCEPT SELECT * FROM definer_columns)
    FROM principals p
$attestation$;
REVOKE ALL ON FUNCTION public.trove_check_task_observation_finalization() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.trove_check_task_observation_finalization() TO trove_task_finalization_worker_draft;
EXECUTE pg_catalog.format('ALTER FUNCTION public.trove_check_task_observation_finalization() OWNER TO %I',
    (SELECT pg_catalog.pg_get_userbyid(datdba) FROM pg_catalog.pg_database WHERE datname = pg_catalog.current_database()));

IF public.trove_check_task_observation_finalization() IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'Task observation finalization installation failed attestation';
END IF;

END;
$install$;
