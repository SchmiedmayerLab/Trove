-- This source file is part of the Trove open-source project
-- SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
-- SPDX-License-Identifier: MIT

\getenv runtime_name DATABASE_USERNAME
\getenv cleanup_mode DATABASE_RUNTIME_CLEANUP
\getenv finalization_enabled TASK_OBSERVATION_FINALIZATION_ENABLED
\if :{?finalization_enabled}
\else
    \set finalization_enabled false
\endif
\if :{?cleanup_mode}
    SELECT :'cleanup_mode'::boolean AS cleanup_mode \gset
\else
    \set cleanup_mode false
\endif
BEGIN;
SELECT pg_advisory_xact_lock(hashtext('trove-runtime-provisioning'));
SELECT to_regclass('public.audit_events') IS NULL
    OR to_regclass('public._fluent_migrations') IS NULL AS missing_schema
\gset
\if :missing_schema
    DO $$ BEGIN RAISE EXCEPTION 'Initialize the database schema before granting runtime access'; END $$;
\endif

SELECT to_regprocedure('public.trove_check_task_observation_finalization()') IS NOT NULL AS finalization_installed
\gset
SELECT :'runtime_name' IN ('trove_task_finalization_worker_draft', 'trove_task_finalization_owner_draft') AS reserved_finalization_role
\gset
\if :reserved_finalization_role
    DO $$ BEGIN RAISE EXCEPTION 'Finalization principals cannot be provisioned as general runtime logins'; END $$;
\endif
\if :finalization_enabled
    SELECT EXISTS (
        SELECT 1
        FROM pg_catalog.pg_proc p
        JOIN pg_catalog.pg_database d ON d.datname = pg_catalog.current_database()
        JOIN pg_catalog.pg_language l ON l.oid = p.prolang
        WHERE p.oid = pg_catalog.to_regprocedure('public.trove_check_task_observation_finalization()')
            AND p.proowner = d.datdba AND p.prokind = 'f' AND NOT p.prosecdef
            AND pg_catalog.has_function_privilege(current_user, p.oid, 'EXECUTE WITH GRANT OPTION')
            AND p.prorettype = 'pg_catalog.bool'::pg_catalog.regtype AND NOT p.proretset
            AND p.provolatile = 's' AND l.lanname = 'sql' AND p.proconfig = ARRAY['search_path=pg_catalog']
            AND pg_catalog.encode(pg_catalog.sha256(pg_catalog.convert_to(p.prosrc, 'UTF8')), 'hex')
                = 'c523936f74dca86b12845f7e12d070cca8daac391d19c37341d0d1f7a15cba48'
    ) AS finalization_verifier_pinned
    \gset
    \if :finalization_verifier_pinned
    \else
        DO $$ BEGIN RAISE EXCEPTION 'The task observation finalization verifier differs from the reviewed definition'; END $$;
    \endif
    DO $$
    BEGIN
        IF public.trove_check_task_observation_finalization() IS DISTINCT FROM true THEN
            RAISE EXCEPTION 'The task observation finalization contract is incomplete';
        END IF;
    END;
    $$;
\else
    \if :finalization_installed
        DO $$ BEGIN RAISE EXCEPTION 'The operator configuration does not match the task observation finalization schema'; END $$;
    \endif
    DO $$
    BEGIN
        IF NOT EXISTS (
            SELECT 1 FROM pg_catalog.pg_constraint
            WHERE conrelid = pg_catalog.to_regclass('public.task_observation_derivations')
                AND conname = 'task_observation_finalization_closed' AND contype = 'c' AND convalidated
                AND pg_catalog.pg_get_expr(conbin, conrelid) = '(clinical_event_id IS NULL)'
        ) OR pg_catalog.to_regprocedure('public.trove_guard_task_observation_child()') IS NOT NULL
        OR pg_catalog.to_regprocedure(
            'public.trove_bind_task_observation_header(uuid,uuid,bigint,text,uuid,text,text,bytea,text,text)'
        ) IS NOT NULL OR pg_catalog.to_regprocedure(
            'public.trove_write_task_observation_draft(uuid,uuid,bigint,text,uuid,text,text,bytea,text,text,jsonb,jsonb)'
        ) IS NOT NULL THEN
            RAISE EXCEPTION 'The closed task observation finalization contract is incomplete';
        END IF;
    END;
    $$;
\endif

SELECT format('CREATE ROLE %I NOLOGIN NOINHERIT NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS', :'runtime_name')
WHERE NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = :'runtime_name')
\gexec
SELECT EXISTS (
    SELECT 1 FROM pg_roles role WHERE role.rolname = :'runtime_name' AND (
        role.rolsuper OR role.rolinherit OR role.rolcreatedb OR role.rolcreaterole OR role.rolreplication OR role.rolbypassrls
        OR EXISTS (SELECT 1 FROM pg_auth_members WHERE member = role.oid)
        OR EXISTS (SELECT 1 FROM pg_database WHERE datdba = role.oid)
        OR EXISTS (SELECT 1 FROM pg_namespace WHERE nspowner = role.oid)
        OR EXISTS (SELECT 1 FROM pg_class WHERE relowner = role.oid)
        OR EXISTS (SELECT 1 FROM pg_proc WHERE proowner = role.oid)
    )
) AS unsafe_role
\gset
\if :unsafe_role
    DO $$ BEGIN RAISE EXCEPTION 'Refusing to repurpose an owner, privileged, or member role as the application login'; END $$;
\endif

REVOKE CREATE ON SCHEMA public FROM PUBLIC;
SELECT format('REVOKE CREATE, TEMPORARY ON DATABASE %I FROM PUBLIC', current_database()) \gexec
SELECT format('REVOKE ALL ON DATABASE %I FROM %I', current_database(), :'runtime_name') \gexec
SELECT format('GRANT CONNECT ON DATABASE %I TO %I', current_database(), :'runtime_name') \gexec
REVOKE ALL ON SCHEMA public FROM :"runtime_name";
REVOKE ALL ON ALL TABLES IN SCHEMA public FROM :"runtime_name";
REVOKE ALL ON ALL SEQUENCES IN SCHEMA public FROM :"runtime_name";
GRANT USAGE ON SCHEMA public TO :"runtime_name";
\if :finalization_enabled
    GRANT EXECUTE ON FUNCTION public.trove_check_task_observation_finalization() TO :"runtime_name";
\endif
-- A table-level revoke leaves column grants untouched. Reset this login's explicit column ACLs
-- on protected export, account and authoring relations, or throughout public for a dedicated cleanup login.
SELECT format('REVOKE ALL (%I) ON TABLE %I.%I FROM %I', a.attname, n.nspname, c.relname, :'runtime_name')
FROM pg_catalog.pg_attribute a
JOIN pg_catalog.pg_class c ON c.oid = a.attrelid
JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
WHERE n.nspname = 'public' AND a.attnum > 0 AND NOT a.attisdropped
    AND (:'cleanup_mode'::boolean OR c.relname IN (
        'study_export_jobs', 'study_export_files', 'study_export_file_members', 'study_export_index_builds',
        'study_export_capture_builds', 'study_export_capture_members', 'study_export_executions', 'study_export_attempts',
        'study_export_dispatch', 'browser_export_transfers', 'browser_export_session_fences',
        'account_attribute_observations', 'account_attribute_disclosures', 'account_attribute_policy',
        'expired_account_attribute_observations', 'task_observation_sources', 'task_observation_derivations',
        'authoring_jobs', 'inference_connections', 'inference_connection_approvals',
        'inference_credential_versions', 'inference_credential_commands', 'inference_route_registrations',
        'inference_connection_check_attempts', 'hosted_authoring_attempts', 'hosted_authoring_allowance_limits',
        'inference_platform_default', 'inference_platform_default_eligibility', 'integration_credentials',
        'integration_credential_versions', 'integration_credential_assignments',
        'team_memberships', 'team_invitations', 'researcher_identities', 'study_grants', 'initial_teams', 'invitation_code_retirements',
        'recovery_environment', 'recovery_scopes', 'recovery_operations', 'recovery_pending',
        'recovery_writer_attempts', 'recovery_study_identities', 'recovery_reservation_winners', 'recovery_browser_transfers'))
    AND EXISTS (
        SELECT 1 FROM pg_catalog.aclexplode(a.attacl) acl
        WHERE acl.grantee = (SELECT oid FROM pg_catalog.pg_roles WHERE rolname = :'runtime_name')
    )
\gexec
REVOKE ALL ON FUNCTION public.trove_claim_study_export(uuid), public.trove_release_study_export(uuid, uuid),
    public.trove_renew_study_export(uuid, uuid), public.trove_lock_study_export_execution(uuid),
    public.trove_claim_study_export_cleanup(uuid, uuid), public.trove_finish_study_export_cleanup(uuid, uuid),
    public.trove_guard_study_export_file(),
    public.trove_guard_study_export_file_member(), public.trove_guard_study_export_capture(),
    public.trove_guard_browser_export_expiry()
FROM PUBLIC, :"runtime_name";

REVOKE ALL ON public.collection_omissions, public.collection_omission_reasons, public.collection_omission_targets FROM PUBLIC;
REVOKE ALL ON public.account_attribute_observations, public.account_attribute_disclosures,
    public.account_attribute_policy, public.expired_account_attribute_observations FROM PUBLIC;
REVOKE ALL ON FUNCTION public.trove_check_omission_admission_order() FROM PUBLIC, :"runtime_name";
REVOKE ALL ON FUNCTION public.trove_check_account_attribute_disclosure(), public.trove_guard_disclosed_observation_id()
FROM PUBLIC, :"runtime_name";

REVOKE ALL ON public.task_observation_sources, public.task_observation_derivations FROM PUBLIC;
\if :finalization_enabled
\else
REVOKE ALL ON FUNCTION public.trove_guard_task_observation_derivation(), public.trove_guard_clinical_event_source_admission()
FROM PUBLIC, :"runtime_name";
\endif

REVOKE ALL ON public.authoring_jobs FROM PUBLIC;
REVOKE ALL ON public.team_memberships, public.team_invitations, public.researcher_identities, public.study_grants,
    public.initial_teams FROM PUBLIC;
REVOKE ALL ON FUNCTION public.trove_guard_team_memberships_update(), public.trove_guard_team_invitations_update(),
    public.trove_guard_study_grants_update() FROM PUBLIC, :"runtime_name";
REVOKE ALL (id, study_id, owner_key, request_id, base_revision, format, source_digest, source_bytes,
    work_until, status, passages, candidate, applied_revision, attempt, lease_until)
    ON public.authoring_jobs FROM PUBLIC, :"runtime_name";
REVOKE ALL ON FUNCTION public.trove_guard_authoring_source() FROM PUBLIC, :"runtime_name";
REVOKE ALL ON public.inference_connections, public.inference_connection_approvals, public.inference_credential_versions FROM PUBLIC;
REVOKE ALL ON FUNCTION public.trove_guard_inference_connection(),
    public.trove_guard_inference_approval(), public.trove_guard_inference_credential(),
    public.trove_preserve_inference_history() FROM PUBLIC, :"runtime_name";
REVOKE ALL ON public.inference_credential_commands FROM PUBLIC;
REVOKE ALL ON FUNCTION public.trove_guard_inference_credential_command() FROM PUBLIC, :"runtime_name";
REVOKE ALL ON public.inference_platform_default FROM PUBLIC, :"runtime_name";
REVOKE ALL ON FUNCTION public.trove_guard_inference_platform_default() FROM PUBLIC, :"runtime_name";
REVOKE ALL ON public.inference_platform_default_eligibility FROM PUBLIC, :"runtime_name";
REVOKE ALL ON FUNCTION public.trove_guard_inference_default_eligibility() FROM PUBLIC, :"runtime_name";
REVOKE ALL ON public.inference_route_registrations, public.inference_connection_check_attempts FROM PUBLIC, :"runtime_name";
REVOKE ALL ON FUNCTION public.trove_guard_inference_route_registration(), public.trove_require_inference_approval_registration(),
    public.trove_guard_inference_connection_check() FROM PUBLIC, :"runtime_name";
REVOKE ALL ON public.integration_credentials, public.integration_credential_versions, public.integration_credential_assignments
    FROM PUBLIC, :"runtime_name";
REVOKE ALL ON FUNCTION public.trove_guard_integration_credentials(),
    public.trove_guard_integration_credential_versions(), public.trove_guard_integration_credential_assignments()
    FROM PUBLIC, :"runtime_name";
REVOKE ALL ON public.hosted_authoring_attempts, public.hosted_authoring_allowance_limits FROM PUBLIC, :"runtime_name";
REVOKE ALL ON FUNCTION public.trove_guard_hosted_authoring_attempt(), public.trove_lock_hosted_authoring_allowance(), public.trove_guard_inference_ledger()
    FROM PUBLIC, :"runtime_name";

-- Recovery gates remain private to the installer, including after a restore without ACLs.
REVOKE ALL ON public.recovery_environment, public.recovery_scopes, public.recovery_operations,
    public.recovery_pending, public.recovery_writer_attempts, public.recovery_study_identities, public.recovery_reservation_winners, public.recovery_browser_transfers
    FROM PUBLIC, :"runtime_name";
REVOKE ALL ON FUNCTION public.trove_recovery_inactive(), public.trove_recovery_environment(text, uuid, uuid, bigint, bigint),
    public.trove_recovery_gate(text, uuid, uuid, bigint, jsonb, uuid, bytea, bytea),
    public.trove_recovery_candidate(text, uuid, uuid, bigint, jsonb, uuid, bytea, bigint, bytea, uuid, bytea),
    public.trove_recovery_study_ownership(), public.trove_recovery_study_identity_history(), public.trove_recovery_artifact_retirement(),
    public.trove_recovery_source_retirement_commit(), public.trove_recovery_browser_commit()
    FROM PUBLIC, :"runtime_name";
GRANT EXECUTE ON FUNCTION public.trove_recovery_inactive() TO :"runtime_name";

\if :cleanup_mode
-- Cleanup gets only sweep metadata, reference probes and the fenced cleanup transition.
GRANT SELECT ON public.stored_artifacts TO :"runtime_name";
GRANT UPDATE (state, cleanup_after, last_deleted_at) ON public.stored_artifacts TO :"runtime_name";
GRANT SELECT (artifact_id) ON public.enrollment_consents, public.published_studies, public.clinical_recording_attachments TO :"runtime_name";
GRANT SELECT (response_artifact_id) ON public.task_completions TO :"runtime_name";
GRANT INSERT ON public.audit_events TO :"runtime_name";
GRANT SELECT (job_id, attempt_id, cleanup_after) ON public.study_export_attempts TO :"runtime_name";
GRANT SELECT (id, attempt_id, lease_expires_at) ON public.study_export_executions TO :"runtime_name";
GRANT SELECT (id, attempt_id) ON public.study_export_files TO :"runtime_name";
GRANT EXECUTE ON FUNCTION public.trove_claim_study_export_cleanup(uuid, uuid),
    public.trove_finish_study_export_cleanup(uuid, uuid) TO :"runtime_name";
\else
GRANT SELECT, INSERT, UPDATE, DELETE ON
    public.groups, public.studies, public.components, public.component_schedules,
    public.participants, public.invitation_codes, public.stored_artifacts,
    public.notification_devices
TO :"runtime_name";
-- Ordinary code admission retains append-only native retirement evidence.
GRANT SELECT, INSERT ON public.invitation_code_retirements TO :"runtime_name";
REVOKE ALL (id, participant_id, study_id, invitation_code_id, current_revision, state_version,
    ends_at, withdrawn_at, participation_data, created_at, updated_at, task_closure_base) ON public.enrollments FROM :"runtime_name";
GRANT SELECT, INSERT ON public.enrollments TO :"runtime_name";
GRANT UPDATE (current_revision, state_version, ends_at, withdrawn_at, updated_at, task_closure_base) ON public.enrollments TO :"runtime_name";
GRANT SELECT, INSERT ON public.task_observation_sources, public.task_observation_derivations TO :"runtime_name";
GRANT UPDATE (source_id) ON public.task_observation_derivations TO :"runtime_name";
-- Outcome claims are written by the receipt triggers. The runtime has no direct access.
GRANT SELECT, INSERT ON public.task_sessions, public.task_completions, public.task_failures, public.task_excusals TO :"runtime_name";
GRANT SELECT, INSERT, UPDATE ON public.study_lifecycles TO :"runtime_name";
GRANT SELECT, INSERT ON public.study_lifecycle_transitions TO :"runtime_name";
GRANT SELECT, INSERT ON public.account_attribute_observations TO :"runtime_name";
GRANT SELECT ON public.account_attribute_policy TO :"runtime_name";
GRANT INSERT ON public.account_attribute_disclosures TO :"runtime_name";
GRANT DELETE ON public.expired_account_attribute_observations TO :"runtime_name";
-- Export capture and archive evidence is append-only. Lease transitions use security-definer functions.
GRANT SELECT, INSERT ON public.study_export_jobs, public.study_export_files, public.study_export_file_members TO :"runtime_name";
GRANT INSERT ON public.study_export_index_builds TO :"runtime_name";
GRANT INSERT ON public.study_export_capture_builds TO :"runtime_name";
GRANT SELECT, INSERT ON public.study_export_capture_members TO :"runtime_name";
GRANT SELECT ON public.study_export_executions TO :"runtime_name";
GRANT INSERT (id) ON public.study_export_executions TO :"runtime_name";
GRANT SELECT, INSERT ON public.study_export_dispatch TO :"runtime_name";
GRANT UPDATE (not_before, denied, dispatch_version) ON public.study_export_dispatch TO :"runtime_name";
GRANT EXECUTE ON FUNCTION public.trove_claim_study_export(uuid), public.trove_release_study_export(uuid, uuid),
    public.trove_renew_study_export(uuid, uuid), public.trove_lock_study_export_execution(uuid) TO :"runtime_name";
GRANT SELECT, INSERT, DELETE ON public.browser_export_transfers, public.browser_export_session_fences TO :"runtime_name";
GRANT UPDATE (state, bytes_sent, expires_at) ON public.browser_export_transfers TO :"runtime_name";
GRANT UPDATE (closed, expires_at) ON public.browser_export_session_fences TO :"runtime_name";
GRANT SELECT, INSERT ON public.published_studies, public.enrollment_consents TO :"runtime_name";
-- Language approvals are written once; a trigger admits only their revocation afterwards.
GRANT SELECT, INSERT ON public.questionnaire_language_approvals TO :"runtime_name";
GRANT UPDATE (revoked_at, revoked_by_issuer, revoked_by_subject) ON public.questionnaire_language_approvals TO :"runtime_name";
GRANT SELECT, INSERT ON public.task_occurrences TO :"runtime_name";
REVOKE UPDATE (assigned_version, projection) ON public.task_occurrences FROM :"runtime_name";
GRANT UPDATE (invalidated_version, invalidated_at) ON public.task_occurrences TO :"runtime_name";
GRANT SELECT, INSERT, DELETE ON public.task_sync_cursors TO :"runtime_name";
GRANT SELECT, INSERT ON public.native_collection_reconciliations TO :"runtime_name";
GRANT UPDATE (instruction, completed_at) ON public.native_collection_reconciliations TO :"runtime_name";
GRANT SELECT, INSERT ON public.authoring_jobs TO :"runtime_name";
GRANT UPDATE (status, source_bytes, passages, candidate, applied_revision, attempt, lease_until) ON public.authoring_jobs TO :"runtime_name";
GRANT SELECT, INSERT ON public.study_delegations, public.study_publication_candidates TO :"runtime_name";
GRANT UPDATE (revoked_at) ON public.study_delegations TO :"runtime_name";
-- Team memberships, invitations and study grants are never deleted. Changes update the named columns only.
GRANT SELECT, INSERT ON public.team_memberships, public.team_invitations, public.study_grants TO :"runtime_name";
GRANT UPDATE (role, updated_at, version, removed_at, removed_by_issuer, removed_by_subject) ON public.team_memberships TO :"runtime_name";
GRANT UPDATE (revoked_at, revoked_by_issuer, revoked_by_subject, accepted_at, accepted_issuer, accepted_subject, membership_id)
    ON public.team_invitations TO :"runtime_name";
GRANT UPDATE (revoked_at, revoked_by_issuer, revoked_by_subject) ON public.study_grants TO :"runtime_name";
-- The names of provisioned initial teams are written once and kept.
GRANT SELECT, INSERT ON public.initial_teams TO :"runtime_name";
-- People recorded at sign-in are refreshed at each sign-in. The runtime may delete their rows.
GRANT SELECT, INSERT, DELETE ON public.researcher_identities TO :"runtime_name";
GRANT UPDATE (identity_kind, identity, email, display_name, last_seen_at) ON public.researcher_identities TO :"runtime_name";
GRANT SELECT, INSERT ON public.source_bindings TO :"runtime_name";
GRANT SELECT, INSERT ON public.source_installations TO :"runtime_name";
GRANT UPDATE (revoked_at) ON public.source_installations TO :"runtime_name";
GRANT UPDATE (revoked_at) ON public.source_bindings TO :"runtime_name";
GRANT SELECT, INSERT ON public.source_identity_keys, public.source_identity_key_envelopes TO :"runtime_name";
GRANT SELECT, INSERT ON public.audit_events TO :"runtime_name";
GRANT SELECT ON public.inference_connections, public.inference_connection_approvals TO :"runtime_name";
GRANT INSERT (id, group_id, label, route_id, default_revision, default_grant_sequence)
    ON public.inference_connections TO :"runtime_name";
GRANT INSERT (id, connection_id, route_generation, route_revision, purpose, evidence_sha256, valid_from, valid_until, principal_scope)
    ON public.inference_connection_approvals TO :"runtime_name";
GRANT UPDATE (disabled_at, platform_assignment_id, platform_version_id, credential_selection_audit_id) ON public.inference_connections TO :"runtime_name";
GRANT UPDATE (revoked_at) ON public.inference_connection_approvals TO :"runtime_name";
GRANT SELECT ON public.inference_credential_versions TO :"runtime_name";
GRANT INSERT (id, connection_id, secret_resource, aws_secret_arn, state, created_at) ON public.inference_credential_versions TO :"runtime_name";
GRANT UPDATE (state, secret_version, aws_secret_version, aws_secret_arn, last_four, activation_audit_id) ON public.inference_credential_versions TO :"runtime_name";
GRANT SELECT ON public.inference_credential_commands TO :"runtime_name";
GRANT INSERT (id, group_id, connection_id, operation, target_id, actor_issuer, actor_subject, request_id, revision_id, credential_selection_audit_id, key_id, credential_mac)
    ON public.inference_credential_commands TO :"runtime_name";
GRANT UPDATE (receipt) ON public.inference_credential_commands TO :"runtime_name";
GRANT SELECT ON public.inference_platform_default TO :"runtime_name";
GRANT UPDATE (revision, route_id, route_generation, audit_id) ON public.inference_platform_default TO :"runtime_name";
GRANT SELECT ON public.inference_platform_default_eligibility TO :"runtime_name";
GRANT INSERT (default_revision, group_id, sequence, eligible, audit_id) ON public.inference_platform_default_eligibility TO :"runtime_name";
GRANT SELECT ON public.inference_route_registrations, public.inference_connection_check_attempts TO :"runtime_name";
GRANT SELECT ON public.integration_credentials, public.integration_credential_versions, public.integration_credential_assignments
    TO :"runtime_name";
GRANT INSERT (id, owner_group_id, adapter, target, target_revision, operation, label, creation_audit_id)
    ON public.integration_credentials TO :"runtime_name";
GRANT UPDATE (revocation_audit_id) ON public.integration_credentials TO :"runtime_name";
GRANT INSERT (id, credential_id, secret_resource, state, key_id, credential_mac) ON public.integration_credential_versions TO :"runtime_name";
GRANT UPDATE (state, secret_version, secret_arn, activation_audit_id, retirement_audit_id)
    ON public.integration_credential_versions TO :"runtime_name";
GRANT INSERT (id, credential_id, group_id, grant_audit_id) ON public.integration_credential_assignments TO :"runtime_name";
GRANT UPDATE (revocation_audit_id) ON public.integration_credential_assignments TO :"runtime_name";
GRANT INSERT (audit_id, credential_id, platform_assignment_id, platform_version_id, credential_selection_audit_id,
    route_id, route_generation, route_revision, evidence_sha256,
    upstream_allowance_id, reserved_at, reserved_input, reserved_output, settlement_digest)
    ON public.inference_connection_check_attempts TO :"runtime_name";
GRANT UPDATE (settled_at, result, measured_input, measured_output, settlement_digest) ON public.inference_connection_check_attempts TO :"runtime_name";
GRANT SELECT ON public.hosted_authoring_attempts, public.hosted_authoring_allowance_limits TO :"runtime_name";
GRANT INSERT (audit_id, job_id, request_id, component_id, source_digest, passages_digest, questionnaire_digest,
    previous_review_digest, approval_id, credential_id, platform_assignment_id, platform_version_id, credential_selection_audit_id,
    route_id, route_generation, allowance_id, reserved_at, reserved_input, reserved_output, settlement_digest)
    ON public.hosted_authoring_attempts TO :"runtime_name";
GRANT UPDATE (settled_at, outcome, measured_input, measured_output, settlement_digest) ON public.hosted_authoring_attempts TO :"runtime_name";
GRANT SELECT, INSERT ON public.clinical_events, public.clinical_event_representations, public.clinical_event_nodes,
    public.clinical_point_facts, public.study_data_grants, public.clinical_source_records,
    public.clinical_record_events, public.clinical_output_bindings, public.clinical_record_retractions,
    public.clinical_retraction_reversals, public.clinical_questionnaire_contexts, public.clinical_point_derivations,
    public.clinical_output_dependencies,
    public.clinical_attribution_commands TO :"runtime_name";
-- Omissions and their study targets are append-only, like the clinical custody they describe.
GRANT SELECT, INSERT ON public.collection_omissions, public.collection_omission_reasons, public.collection_omission_targets
TO :"runtime_name";
GRANT SELECT, INSERT ON public.recording_transfers, public.recording_transfer_attempts, public.recording_transfer_receipts,
    public.clinical_recording_attachments TO :"runtime_name";
-- Provider collection state is updated in place; its identity scopes, coverage and conversion instants are append-only.
-- Nothing provider-related is deleted at runtime, and dispatch budgets are seeded by the migration.
GRANT SELECT, INSERT, UPDATE ON public.provider_registrations, public.provider_connections, public.provider_link_intents,
    public.provider_checkpoints, public.provider_worker_states TO :"runtime_name";
GRANT SELECT, INSERT ON public.provider_staged_records, public.provider_query_coverage, public.provider_conversion_instants,
    public.provider_global_scopes TO :"runtime_name";
GRANT UPDATE (event_id) ON public.provider_staged_records TO :"runtime_name";
GRANT SELECT, UPDATE ON public.provider_dispatch_budgets TO :"runtime_name";

\endif

-- This status function reveals only whether TimescaleDB is preloaded.
CREATE OR REPLACE FUNCTION public.trove_timescale_preloaded() RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog
AS $$
    SELECT EXISTS (
        SELECT 1 FROM unnest(string_to_array(current_setting('shared_preload_libraries'), ',')) AS library(name)
        WHERE btrim(name) = 'timescaledb'
    )
$$;
SELECT format('ALTER FUNCTION public.trove_timescale_preloaded() OWNER TO %I', current_user) \gexec
REVOKE ALL ON FUNCTION public.trove_timescale_preloaded() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.trove_timescale_preloaded() TO :"runtime_name";
COMMIT;
