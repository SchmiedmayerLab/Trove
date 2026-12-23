-- SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
-- SPDX-License-Identifier: MIT
-- One PostgreSQL snapshot. LIMIT + 1 detects overflow without qualifying a partial closure.
BEGIN TRANSACTION ISOLATION LEVEL REPEATABLE READ READ ONLY;
-- Application relations below are explicitly qualified. Exclude public overloads.
SET LOCAL search_path = pg_catalog;
SET LOCAL row_security = off;
SET LOCAL statement_timeout = '60s';
SET LOCAL lock_timeout = '15s';
SET LOCAL transaction_timeout = '120s';
-- Refuse ambiguous catalog state before planning or reading application tables.
-- Even a privileged reader must not qualify an RLS-enabled relation; a role
-- change or an inherited relation could otherwise hide a completed export.
DO $artifact_snapshot_guard$
BEGIN
    IF pg_catalog.current_setting('transaction_read_only') <> 'on'
       OR pg_catalog.current_setting('transaction_isolation') <> 'repeatable read'
       OR pg_catalog.current_setting('row_security') <> 'off'
       OR pg_catalog.current_schemas(false) <> ARRAY['pg_catalog']::pg_catalog.name[]
       OR pg_catalog.pg_my_temp_schema() <> 0 THEN
        RAISE EXCEPTION 'Unsafe recovered artifact snapshot';
    END IF;
    IF EXISTS (
        SELECT 1 FROM (VALUES
            ('clinical_event_nodes'), ('clinical_events'), ('clinical_recording_attachments'),
            ('enrollment_consents'), ('enrollments'), ('published_studies'), ('recording_transfer_attempts'),
            ('recording_transfer_receipts'), ('recording_transfers'), ('source_bindings'), ('stored_artifacts'),
            ('studies'), ('study_export_files'), ('task_completions'), ('task_occurrences'), ('task_sessions')
        ) AS required(name)
        LEFT JOIN pg_catalog.pg_namespace n ON n.nspname = 'public'
        LEFT JOIN pg_catalog.pg_class c ON c.relnamespace = n.oid AND c.relname::text = required.name
        WHERE c.oid IS NULL OR c.relkind <> 'r' OR c.relpersistence <> 'p' OR c.relrowsecurity OR c.relforcerowsecurity
           OR EXISTS (SELECT 1 FROM pg_catalog.pg_inherits i WHERE i.inhrelid = c.oid OR i.inhparent = c.oid)
    ) THEN
        RAISE EXCEPTION 'Unsafe recovered artifact relation';
    END IF;
END;
$artifact_snapshot_guard$;
WITH registry AS MATERIALIZED (
    SELECT id, owner_id, CASE WHEN octet_length(purpose) <= 32 THEN purpose END AS purpose,
           CASE WHEN octet_length(digest) = 64 THEN digest END AS digest, byte_count, study_id, group_id,
           participant_id, source_binding_id, CASE WHEN octet_length(state) <= 32 THEN state END AS state,
           cleanup_after, last_deleted_at
    FROM public.stored_artifacts LIMIT 10001
), consents AS MATERIALIZED (
    SELECT artifact_id, enrollment_id, evidence_digest, evidence_key FROM public.enrollment_consents LIMIT 10001
), publications AS MATERIALIZED (
    SELECT artifact_id, study_id, bundle_digest, bundle_key FROM public.published_studies LIMIT 10001
), completions AS MATERIALIZED (
    SELECT id, task_id, session_id, response_artifact_id,
           CASE WHEN octet_length(receipt) <= 65536 THEN receipt END AS receipt
    FROM public.task_completions LIMIT 10001
), attachments AS MATERIALIZED (
    SELECT node_id, artifact_id, attachment_path,
           CASE WHEN octet_length(content_evidence) <= 1024 THEN content_evidence END AS content_evidence
    FROM public.clinical_recording_attachments LIMIT 10001
), limits AS MATERIALIZED (
    SELECT (SELECT count(*) FROM registry) <= 10000
       AND ((SELECT count(*) FROM consents) + (SELECT count(*) FROM publications)
          + (SELECT count(*) FROM completions) + (SELECT count(*) FROM attachments)) <= 10000 AS within_limit,
       EXISTS (SELECT 1 FROM public.study_export_files) AS completed_exports
), task_budget AS MATERIALIZED (
    SELECT COALESCE(sum(COALESCE(octet_length(c.receipt), 0)::bigint + COALESCE(octet_length(ts.evidence), 0)
        + COALESCE(octet_length(t.projection), 0) + COALESCE(octet_length(p.task_plan::text), 0)), 0) <= 67108864 AS within_limit
    FROM completions c
    CROSS JOIN limits l
    LEFT JOIN public.task_sessions ts ON ts.id = c.session_id AND ts.task_id = c.task_id
    LEFT JOIN public.task_occurrences t ON t.id = c.task_id
    LEFT JOIN public.published_studies p ON p.id = t.publication_id
    WHERE l.within_limit AND NOT l.completed_exports
), task_evidence AS MATERIALIZED (
    SELECT c.id, c.task_id, c.session_id, c.response_artifact_id, t.enrollment_id, e.study_id, s.group_id, t.assigned_version, p.revision,
           p.id AS publication_id, p.study_id AS publication_study, p.artifact_id AS publication_artifact,
           p.bundle_digest, CASE WHEN octet_length(p.task_plan::text) <= 1048576 THEN p.task_plan END AS task_plan,
           CASE WHEN octet_length(c.receipt) <= 65536 AND c.receipt IS JSON OBJECT WITH UNIQUE KEYS
                THEN c.receipt::jsonb END AS receipt_json,
           CASE WHEN octet_length(ts.evidence) <= 65536 AND ts.evidence IS JSON OBJECT WITH UNIQUE KEYS
                THEN ts.evidence::jsonb END AS session_json,
           CASE WHEN octet_length(t.projection) <= 65536 AND t.projection IS JSON OBJECT WITH UNIQUE KEYS
                THEN t.projection::jsonb END AS occurrence_json
    FROM completions c
    CROSS JOIN limits l
    CROSS JOIN task_budget budget
    LEFT JOIN public.task_sessions ts ON ts.id = c.session_id AND ts.task_id = c.task_id
    LEFT JOIN public.task_occurrences t ON t.id = c.task_id
    LEFT JOIN public.enrollments e ON e.id = t.enrollment_id
    LEFT JOIN public.studies s ON s.id = e.study_id
    LEFT JOIN public.published_studies p ON p.id = t.publication_id
    WHERE l.within_limit AND budget.within_limit AND NOT l.completed_exports
), recording_evidence AS MATERIALIZED (
    SELECT b.node_id, b.artifact_id, b.attachment_path, sb.participant_id, n.source_id, n.event_id,
           n.full_url, n.ordinal, n.resource_type,
           r.stored_sha256, r.stored_byte_count, r.expires_at, r.verified_at,
           tr.source_id AS transfer_source,
           CASE WHEN octet_length(tr.declaration) <= 65536 THEN tr.declaration END AS declaration, tr.declaration_sha256,
           octet_length(ev.raw_bytes) AS event_bytes, octet_length(ev.target_intent) AS intent_bytes,
           CASE WHEN octet_length(tr.declaration) BETWEEN 1 AND 65536
                       AND tr.declaration IS JSON OBJECT WITH UNIQUE KEYS
                THEN tr.declaration::jsonb END AS d,
           CASE WHEN octet_length(b.content_evidence) BETWEEN 1 AND 1024
                       AND b.content_evidence IS JSON OBJECT WITH UNIQUE KEYS
                THEN b.content_evidence::jsonb END AS content
    FROM attachments b
    CROSS JOIN limits l
    LEFT JOIN public.clinical_event_nodes n ON n.id = b.node_id
    LEFT JOIN public.source_bindings sb ON sb.id = n.source_id
    LEFT JOIN public.recording_transfer_receipts r ON r.artifact_id = b.artifact_id
    LEFT JOIN public.recording_transfer_attempts a ON a.artifact_id = r.artifact_id
    LEFT JOIN public.recording_transfers tr ON tr.id = a.transfer_row_id
    LEFT JOIN public.clinical_events ev ON ev.id = n.event_id AND ev.source_id = n.source_id
    WHERE l.within_limit AND NOT l.completed_exports
), recording_budget AS MATERIALIZED (
    SELECT COALESCE(sum(COALESCE(event_bytes, 0)::bigint + COALESCE(intent_bytes, 0) + COALESCE(octet_length(declaration), 0)
                   + COALESCE(octet_length(content::text), 0)), 0) <= 67108864 AS within_limit
    FROM recording_evidence
), recordings AS MATERIALIZED (
    SELECT r.*, entry.document, intent.canonical_intent,
           intent.valid_intent AND intent.event_intent = ev.target_intent AS valid_intent,
           CASE WHEN jsonb_typeof(r.d -> 'effectiveAt') = 'number' THEN
               CASE WHEN (r.d ->> 'effectiveAt')::numeric BETWEEN -978307200 AND 252423993599
                    THEN to_json((round((r.d ->> 'effectiveAt')::numeric * 1000000) / 1000000)::double precision)::text END
           END AS canonical_start,
           CASE WHEN jsonb_typeof(r.d -> 'effectiveEnd') = 'number' THEN
               CASE WHEN (r.d ->> 'effectiveEnd')::numeric BETWEEN -978307200 AND 252423993599
                    THEN to_json((round((r.d ->> 'effectiveEnd')::numeric * 1000000) / 1000000)::double precision)::text END
           END AS canonical_end
    FROM recording_evidence r
    CROSS JOIN recording_budget budget
    LEFT JOIN public.clinical_events ev ON ev.id = r.event_id AND ev.source_id = r.source_id AND budget.within_limit
    CROSS JOIN LATERAL (
        SELECT CASE WHEN budget.within_limit AND r.event_bytes BETWEEN 1 AND 16777216
                          AND encode(sha256(ev.raw_bytes), 'hex') = ev.raw_sha256
                    THEN CASE WHEN convert_from(ev.raw_bytes, 'UTF8') IS JSON OBJECT WITH UNIQUE KEYS
                         THEN convert_from(ev.raw_bytes, 'UTF8')::jsonb -> 'entry' END END AS entries
    ) event_entries
    -- FHIRPointProjection.index requires a unique resource address. An ordinal
    -- alone cannot distinguish two resources claiming the same fullUrl.
    CROSS JOIN LATERAL (
        SELECT CASE WHEN jsonb_typeof(event_entries.entries) = 'array' THEN
                    CASE WHEN (SELECT count(*) FROM jsonb_array_elements(event_entries.entries) AS items(item)
                               WHERE item ->> 'fullUrl' = r.full_url) = 1
                         THEN event_entries.entries -> r.ordinal::integer END END AS document
    ) entry
    -- EventTargetIntent canonicalizes all targets and sorts their output addresses.
    -- Recording admission then selects exactly those consents naming this output.
    CROSS JOIN LATERAL (
        SELECT '[' || string_agg(format('{"consentId":%s,"outputFullUrls":[%s]}',
                   target -> 'consentId', outputs.canonical), ',' ORDER BY (target ->> 'consentId') COLLATE "C") || ']'
                   AS event_intent,
               '[' || string_agg(format('{"consentId":%s,"outputFullUrls":[%s]}',
                   target -> 'consentId', to_json(r.full_url)), ',' ORDER BY (target ->> 'consentId') COLLATE "C")
                   FILTER (WHERE outputs.selected) || ']' AS canonical_intent,
               count(*) BETWEEN 1 AND 16 AND count(DISTINCT target ->> 'consentId') = count(*)
               AND count(*) FILTER (WHERE outputs.selected) > 0
               AND bool_and(COALESCE(target ->> 'consentId' ~ '^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$'
                   AND outputs.valid, false)) AS valid_intent
        FROM jsonb_array_elements(CASE WHEN r.intent_bytes BETWEEN 1 AND 524288
                  AND ev.target_intent IS JSON ARRAY WITH UNIQUE KEYS THEN
                    CASE WHEN jsonb_array_length(ev.target_intent::jsonb) <= 16 THEN ev.target_intent::jsonb ELSE '[]'::jsonb END
                  ELSE '[]'::jsonb END) AS targets(target)
        CROSS JOIN LATERAL (
            SELECT string_agg(value::text, ',' ORDER BY (value #>> '{}') COLLATE "C") AS canonical,
                   bool_or(value = to_jsonb(r.full_url)) AS selected,
                   count(*) BETWEEN 1 AND 512 AND count(DISTINCT value) = count(*)
                   AND bool_and(COALESCE(jsonb_typeof(value) = 'string'
                       AND octet_length(value #>> '{}') BETWEEN 1 AND 512 AND (value #>> '{}') COLLATE "C" ~ '^[!-~]+$', false)) AS valid
            FROM jsonb_array_elements(CASE WHEN jsonb_typeof(target -> 'outputFullUrls') = 'array' THEN
                     CASE WHEN jsonb_array_length(target -> 'outputFullUrls') <= 512 THEN target -> 'outputFullUrls' ELSE '[]'::jsonb END
                     ELSE '[]'::jsonb END) AS items(value)
        ) outputs
    ) intent
    WHERE budget.within_limit
), accepted AS MATERIALIZED (
    SELECT c.artifact_id, c.enrollment_id AS owner_id, 'consent' AS purpose,
           e.study_id, s.group_id, NULL::uuid AS participant_id, NULL::uuid AS source_binding_id,
           c.evidence_digest AS digest, c.evidence_key AS key, NULL::bigint AS byte_count,
           s.id IS NOT NULL AND c.evidence_key IS NOT NULL AS valid
    FROM consents c
    CROSS JOIN limits l
    LEFT JOIN public.enrollments e ON e.id = c.enrollment_id
    LEFT JOIN public.studies s ON s.id = e.study_id
    WHERE l.within_limit AND NOT l.completed_exports
    UNION ALL
    SELECT p.artifact_id, p.study_id, 'publication', p.study_id, s.group_id, NULL, NULL,
           p.bundle_digest, p.bundle_key, NULL, s.id IS NOT NULL AND p.bundle_key IS NOT NULL
    FROM publications p
    CROSS JOIN limits l
    LEFT JOIN public.studies s ON s.id = p.study_id
    WHERE l.within_limit AND NOT l.completed_exports
    UNION ALL
    SELECT t.response_artifact_id, t.enrollment_id, 'taskResponse', t.study_id, t.group_id, NULL, NULL,
           CASE WHEN octet_length(t.receipt_json ->> 'responseSHA256') = 64 THEN t.receipt_json ->> 'responseSHA256' END, NULL, NULL,
           COALESCE(t.group_id IS NOT NULL AND t.publication_study = t.study_id
             AND lower(t.receipt_json ->> 'id') = t.id::text
             AND t.receipt_json ->> 'taskId' = t.task_id
             AND lower(t.receipt_json ->> 'sessionId') = t.session_id::text
             AND lower(t.receipt_json ->> 'consentId') = consent.id::text
             AND consent.enrollment_id = t.enrollment_id AND consent.revision = t.revision
             AND lower(consent.presentation_proof ->> 'presentationID') = t.publication_id::text
             AND t.receipt_json -> 'revision' = to_jsonb(t.revision)
             AND t.session_json #> '{instrument,revision}' = to_jsonb(t.revision)
             AND lower(t.session_json #>> '{instrument,studyID}') = t.study_id::text
             AND lower(t.session_json #>> '{instrument,publicationID}') = t.publication_id::text
             AND lower(t.session_json #>> '{instrument,artifactID}') = t.publication_artifact::text
             AND jsonb_typeof(t.receipt_json -> 'questionnaireSHA256') = 'string'
             AND jsonb_typeof(t.receipt_json -> 'responseSHA256') = 'string'
             AND t.receipt_json ->> 'questionnaireSHA256' ~ '^[0-9a-f]{64}$'
             AND t.receipt_json -> 'questionnaireSHA256' = t.session_json #> '{instrument,sha256}'
             AND t.receipt_json -> 'language' = t.session_json -> 'language'
             AND jsonb_typeof(t.receipt_json -> 'language') = 'string'
             AND t.receipt_json -> 'subjectIdentifier' = t.session_json -> 'subjectIdentifier'
             -- StudyDataIdentifiers.subject uses the authoritative lowercase UUIDs.
             AND t.receipt_json -> 'subjectIdentifier' = jsonb_build_object(
                 'system', 'urn:trove:study:' || t.study_id::text || ':participants', 'value', t.enrollment_id::text)
             AND t.receipt_json -> 'performanceWindow' = t.session_json -> 'window'
             AND jsonb_typeof(t.receipt_json -> 'performanceWindow') = 'object'
             AND t.occurrence_json ->> 'id' = t.task_id
             AND lower(t.occurrence_json ->> 'enrollmentId') = t.enrollment_id::text
             AND lower(t.occurrence_json ->> 'publicationId') = t.publication_id::text
             AND lower(t.occurrence_json ->> 'artifactId') = t.publication_artifact::text
             AND t.occurrence_json ->> 'bundleSha256' = t.bundle_digest
             AND t.occurrence_json -> 'revision' = to_jsonb(t.revision)
             AND t.session_json -> 'assignmentVersion' = to_jsonb(t.assigned_version)
             AND t.occurrence_json -> 'version' = to_jsonb(t.assigned_version)
             AND pg_input_is_valid(t.occurrence_json ->> 'componentId', 'uuid')
             AND pg_input_is_valid(t.occurrence_json ->> 'scheduleId', 'uuid')
             AND lower(t.occurrence_json ->> 'componentId') = lower(t.session_json #>> '{instrument,componentID}')
             AND t.occurrence_json -> 'language' = t.session_json #> '{instrument,baseLanguage}'
             AND t.occurrence_json -> 'sha256' = t.receipt_json -> 'questionnaireSHA256'
             AND (SELECT count(*) FROM jsonb_array_elements(CASE
                  WHEN octet_length(t.task_plan::text) <= 1048576 AND jsonb_typeof(t.task_plan -> 'schedules') = 'array'
                  THEN t.task_plan -> 'schedules' ELSE '[]'::jsonb END) plan
                  WHERE lower(plan #>> '{schedule,id}') = lower(t.occurrence_json ->> 'scheduleId')
                    AND lower(plan #>> '{schedule,componentId}') = lower(t.occurrence_json ->> 'componentId')
                    AND plan -> 'questionnaireSHA256' = t.receipt_json -> 'questionnaireSHA256'
                    AND plan -> 'language' = t.occurrence_json -> 'language'
                    AND plan -> 'administrationLanguages' @> jsonb_build_array(t.receipt_json -> 'language')) = 1, false)
    FROM task_evidence t
    LEFT JOIN public.enrollment_consents consent ON consent.id = CASE
        WHEN pg_input_is_valid(t.session_json ->> 'consentID', 'uuid') THEN (t.session_json ->> 'consentID')::uuid END
    UNION ALL
    SELECT r.artifact_id, r.participant_id, 'recording', NULL, NULL, r.participant_id, r.source_id,
           r.stored_sha256, NULL, r.stored_byte_count,
           COALESCE(r.participant_id IS NOT NULL AND r.transfer_source = r.source_id AND r.verified_at < r.expires_at
             AND encode(sha256(convert_to(r.declaration, 'UTF8')), 'hex') = r.declaration_sha256
             AND r.d -> 'version' = '1'::jsonb
             AND jsonb_typeof(r.d -> 'attachmentPath') = 'string' AND r.d ->> 'attachmentPath' = r.attachment_path
             AND octet_length(r.attachment_path) BETWEEN 1 AND 512 AND r.attachment_path COLLATE "C" ~ '^[A-Za-z0-9._/-]+$' AND r.attachment_path !~ '(^|/)(\.{1,2})?(/|$)'
             AND jsonb_typeof(r.d -> 'outputFullURL') = 'string' AND r.d ->> 'outputFullURL' = r.full_url AND octet_length(r.full_url) BETWEEN 1 AND 512 AND r.full_url COLLATE "C" ~ '^[!-~]+$'
             AND r.d ->> 'profile' = 'https://grovealliance.org/fhir/healthkit/StructureDefinition/healthkit-recording-document'
             AND ((r.d ->> 'format' = 'location-track-samples'
                   AND (NOT r.d ? 'sourceTypeIdentifier' OR r.d ->> 'sourceTypeIdentifier' = 'HKWorkoutRouteTypeIdentifier'))
                  OR (r.d ->> 'format' = 'beat-interval-series' AND r.d ->> 'sourceTypeIdentifier' = 'HKDataTypeIdentifierHeartbeatSeries'))
             AND r.d #>> '{content,encoding}' IN ('identity', 'zstd')
             AND jsonb_typeof(r.d #> '{content,storedByteCount}') = 'number'
             AND r.d #>> '{content,storedByteCount}' = r.stored_byte_count::text
             AND jsonb_typeof(r.d #> '{content,storedSHA256}') = 'string'
             AND r.d #>> '{content,storedSHA256}' = r.stored_sha256
             AND jsonb_typeof(r.d #> '{content,sourceSHA256}') = 'string'
             AND r.d #>> '{content,sourceSHA256}' ~ '^[0-9a-f]{64}$'
             AND jsonb_typeof(r.d #> '{content,sourceByteCount}') = 'number'
             AND (r.d #>> '{content,sourceByteCount}') ~ '^[1-9][0-9]{0,9}$'
             AND CASE WHEN jsonb_typeof(r.d #> '{content,sourceByteCount}') = 'number'
                      THEN (r.d #>> '{content,sourceByteCount}')::numeric BETWEEN 1 AND 2147483647 ELSE false END
             AND (r.d #>> '{content,encoding}' = 'zstd' OR
                  (r.d #> '{content,storedByteCount}' = r.d #> '{content,sourceByteCount}'
                   AND r.d #> '{content,storedSHA256}' = r.d #> '{content,sourceSHA256}'))
             AND r.canonical_start IS NOT NULL AND r.canonical_end IS NOT NULL
             AND r.canonical_start::numeric <= r.canonical_end::numeric
             AND r.valid_intent AND r.d ->> 'targetIntent' = r.canonical_intent
             -- Rebuild the exact sorted-key v1 declaration, including its nested canonical target string.
             AND r.declaration = format('{"attachmentPath":%s,"content":{"encoding":%s,"sourceByteCount":%s,"sourceSHA256":%s,"storedByteCount":%s,"storedSHA256":%s},"effectiveAt":%s,"effectiveEnd":%s,"format":%s,"outputFullURL":%s,"profile":%s%s,"targetIntent":%s,"version":1}',
                   r.d -> 'attachmentPath', r.d #> '{content,encoding}', r.d #> '{content,sourceByteCount}',
                   r.d #> '{content,sourceSHA256}', r.d #> '{content,storedByteCount}', r.d #> '{content,storedSHA256}',
                   r.canonical_start, r.canonical_end, r.d -> 'format', r.d -> 'outputFullURL', r.d -> 'profile',
                   CASE WHEN r.d ? 'sourceTypeIdentifier' THEN ',"sourceTypeIdentifier":' || (r.d -> 'sourceTypeIdentifier')::text ELSE '' END,
                   to_json(r.canonical_intent))
             -- Bind receiver SHA-1 and declared decoded size to the immutable admitted DocumentReference.
             AND r.content - ARRAY['attachmentSHA1','first','last'] = '{}'::jsonb
             AND r.content ->> 'attachmentSHA1' ~ '^[A-Za-z0-9+/]{26}[AEIMQUYcgkosw048]=$'
             AND r.ordinal BETWEEN 0 AND 511 AND r.resource_type = 'DocumentReference' AND r.document ->> 'fullUrl' = r.full_url
             AND r.document #>> '{resource,resourceType}' = 'DocumentReference'
             AND r.document #> '{resource,meta,profile}' @> jsonb_build_array(r.d -> 'profile')
             -- FHIRSourceTypeEvidence requires one unambiguous repository and a primitive code.
             -- These four extension URIs and the CSV media type come from the pinned Grove registry.
             AND (SELECT count(*) = 1 AND bool_and(COALESCE(
                        ext ->> 'url' = 'https://grovealliance.org/fhir/healthkit/StructureDefinition/healthkit-source-type'
                        AND ext ->> 'valueCode' = CASE WHEN r.d ->> 'format' = 'location-track-samples'
                            THEN 'HKWorkoutRouteTypeIdentifier' ELSE 'HKDataTypeIdentifierHeartbeatSeries' END
                        AND (NOT ext ? 'extension' OR ext -> 'extension' = '[]'::jsonb)
                        AND NOT EXISTS (SELECT 1 FROM jsonb_object_keys(ext) AS key(name)
                            WHERE name LIKE 'value%' AND name <> 'valueCode'), false))
                  FROM jsonb_array_elements(CASE WHEN jsonb_typeof(r.document #> '{resource,extension}') = 'array'
                       THEN r.document #> '{resource,extension}' ELSE '[]'::jsonb END) ext
                  WHERE ext ->> 'url' IN (
                      'https://grovealliance.org/fhir/healthkit/StructureDefinition/healthkit-source-type',
                      'https://grovealliance.org/fhir/sensorkit/StructureDefinition/sensorkit-source-type',
                      'https://grovealliance.org/fhir/providers/StructureDefinition/provider',
                      'https://grovealliance.org/fhir/providers/StructureDefinition/provider-source-type'))
             AND CASE WHEN jsonb_typeof(r.document #> '{resource,content}') = 'array'
                      THEN jsonb_array_length(r.document #> '{resource,content}') = 1 ELSE false END
             AND r.document #>> '{resource,content,0,format,system}' = 'https://grovealliance.org/fhir/mobile/CodeSystem/grove-payload-format'
             AND r.document #>> '{resource,content,0,format,code}' = r.d ->> 'format'
             AND r.document #>> '{resource,content,0,attachment,contentType}' = 'text/csv'
             AND r.document #>> '{resource,content,0,attachment,url}' = r.attachment_path
             AND r.document #> '{resource,content,0,attachment,data}' IS NULL
             AND r.document #> '{resource,content,0,attachment,size}' = r.d #> '{content,sourceByteCount}'
             AND r.document #> '{resource,content,0,attachment,hash}' = r.content -> 'attachmentSHA1'
             -- With no explicit period, a route's decoded bounds are its declared measurement period.
             AND CASE WHEN r.document #> '{resource,context,period}' IS NULL THEN
                     r.d ->> 'format' = 'location-track-samples'
                     AND r.content -> 'first' = r.d -> 'effectiveAt' AND r.content -> 'last' = r.d -> 'effectiveEnd'
                 WHEN pg_input_is_valid(r.document #>> '{resource,context,period,start}', 'timestamp with time zone')
                      AND pg_input_is_valid(r.document #>> '{resource,context,period,end}', 'timestamp with time zone')
                      AND r.document #>> '{resource,context,period,start}' ~ '(Z|[+-][0-9]{2}:[0-9]{2})$'
                      AND r.document #>> '{resource,context,period,end}' ~ '(Z|[+-][0-9]{2}:[0-9]{2})$'
                     THEN extract(epoch FROM (r.document #>> '{resource,context,period,start}')::timestamptz) - 978307200
                              = round(r.canonical_start::numeric, 6)
                      AND extract(epoch FROM (r.document #>> '{resource,context,period,end}')::timestamptz) - 978307200
                              = round(r.canonical_end::numeric, 6)
                 ELSE false END
             AND ((NOT r.content ? 'first' AND NOT r.content ? 'last') OR
                  CASE WHEN jsonb_typeof(r.content -> 'first') = 'number' AND jsonb_typeof(r.content -> 'last') = 'number'
                       THEN (r.content ->> 'first')::numeric BETWEEN r.canonical_start::numeric AND r.canonical_end::numeric
                        AND (r.content ->> 'last')::numeric BETWEEN (r.content ->> 'first')::numeric AND r.canonical_end::numeric
                       ELSE false END), false)
    FROM recordings r
), sizes AS MATERIALIZED (
    SELECT COALESCE((SELECT sum(octet_length(row_to_json(registry)::text)) FROM registry), 0)
         + COALESCE((SELECT sum(octet_length(row_to_json(accepted)::text)) FROM accepted), 0) AS bytes
)
SELECT CASE WHEN NOT l.within_limit OR NOT tasks.within_limit OR NOT budget.within_limit OR sizes.bytes > 8388608
    THEN json_build_object('limit_exceeded', true)
    WHEN l.completed_exports THEN json_build_object('registry', '[]'::json, 'references', '[]'::json, 'completed_exports', 1)
    ELSE json_build_object('registry', COALESCE((SELECT json_agg(registry) FROM registry), '[]'::json),
                          'references', COALESCE((SELECT json_agg(accepted) FROM accepted), '[]'::json), 'completed_exports', 0)
    END
FROM limits l CROSS JOIN task_budget tasks CROSS JOIN recording_budget budget CROSS JOIN sizes;
COMMIT;
