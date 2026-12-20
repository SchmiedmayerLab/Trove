//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Fluent
import FluentPostgresDriver
import SQLKit
import Vapor


/// Serving and cleanup credentials cannot act as the schema owner or reach protected data through another role.
/// Operators provision privileges; application startup only checks them.
enum DatabaseRuntimePrivileges {
    enum Mode: Sendable {
        case serving
        case cleanup
        case taskObservationWorkerDraft
    }

    static var unavailable: Abort {
        Abort(.internalServerError, reason: "Restricted database credentials and protected schemas are required")
    }

    private static let accountAttributePrivilegeQuery: SQLQueryString = """
        SELECT NOT EXISTS (
            SELECT 1 FROM (VALUES
                ('account_attribute_observations', 'r', TRUE, TRUE, FALSE),
                ('account_attribute_disclosures', 'r', FALSE, TRUE, FALSE),
                ('account_attribute_policy', 'r', TRUE, FALSE, FALSE),
                ('expired_account_attribute_observations', 'v', FALSE, FALSE, TRUE)
            ) expected(name, kind, can_select, can_insert, can_delete)
            LEFT JOIN pg_catalog.pg_class c ON c.oid = pg_catalog.to_regclass('public.' || expected.name)
            WHERE c.oid IS NULL OR c.relkind::text <> expected.kind
                OR pg_catalog.has_table_privilege(current_user, c.oid, 'SELECT') <> (NOT cleanup AND expected.can_select)
                OR pg_catalog.has_table_privilege(current_user, c.oid, 'INSERT') <> (NOT cleanup AND expected.can_insert)
                OR pg_catalog.has_table_privilege(current_user, c.oid, 'DELETE') <> (NOT cleanup AND expected.can_delete)
                OR pg_catalog.has_table_privilege(current_user, c.oid,
                    'UPDATE,TRUNCATE,REFERENCES,TRIGGER,MAINTAIN,SELECT WITH GRANT OPTION,INSERT WITH GRANT OPTION,DELETE WITH GRANT OPTION')
                OR pg_catalog.has_any_column_privilege(current_user, c.oid,
                    'UPDATE,REFERENCES,SELECT WITH GRANT OPTION,INSERT WITH GRANT OPTION')
                OR ((cleanup OR NOT expected.can_select) AND pg_catalog.has_any_column_privilege(current_user, c.oid, 'SELECT'))
                OR ((cleanup OR NOT expected.can_insert) AND pg_catalog.has_any_column_privilege(current_user, c.oid, 'INSERT'))
        )
        """

    private static let corePrivilegeQuery: SQLQueryString = """
            reachable_roles AS (
                SELECT * FROM pg_catalog.pg_roles
                WHERE pg_catalog.pg_has_role(current_user, oid, 'MEMBER')
            ), protected_relations AS (
                SELECT c.oid, c.relname, n.nspname
                FROM pg_catalog.pg_class c JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
                WHERE c.relkind IN ('r', 'p') AND n.nspname = 'public'
                    AND c.relname IN ('audit_events', '_fluent_migrations', 'published_studies', 'enrollment_consents', 'enrollments',
                        'invitation_code_retirements',
                        'task_sessions', 'task_completions', 'task_failures', 'task_excusals', 'task_outcome_claims',
                        'task_observation_sources', 'task_observation_derivations',
                        'study_lifecycle_transitions', 'source_bindings',
                        'source_installations', 'study_delegations', 'study_publication_candidates', 'questionnaire_language_approvals',
                        'authoring_jobs', 'source_identity_keys', 'source_identity_key_envelopes', 'task_occurrences',
                        'clinical_events',
                        'clinical_event_representations', 'clinical_source_records', 'clinical_record_events', 'clinical_output_bindings',
                        'clinical_record_retractions', 'clinical_retraction_reversals',
                        'clinical_questionnaire_contexts', 'clinical_point_derivations',
                        'clinical_event_nodes', 'clinical_point_facts', 'study_data_grants', 'clinical_attribution_commands',
                        'recording_transfers', 'recording_transfer_attempts', 'recording_transfer_receipts', 'clinical_recording_attachments',
                        'provider_global_scopes', 'provider_query_coverage', 'provider_conversion_instants',
                        'collection_omissions', 'collection_omission_reasons', 'collection_omission_targets',
                        'account_attribute_observations', 'account_attribute_disclosures', 'account_attribute_policy',
                        'team_memberships', 'team_invitations', 'researcher_identities', 'study_grants', 'initial_teams')
            )
            SELECT
                (SELECT count(*) FROM protected_relations) = 54
                AND current_user = session_user
                AND EXISTS (
                    SELECT 1 FROM pg_catalog.pg_trigger t
                    WHERE t.tgrelid = 'public.enrollments'::regclass AND NOT t.tgisinternal
                        AND t.tgname = 'enrollment_withdrawal_is_terminal' AND t.tgenabled = 'A'
                        AND t.tgtype = 25  -- AFTER UPDATE OR DELETE FOR EACH ROW
                        AND t.tgfoid = pg_catalog.to_regprocedure('public.trove_reject_enrollment_reactivation()')
                )
                AND NOT EXISTS (
                    SELECT 1 FROM (VALUES
                        ('invitation_codes', 'invitation_code_identity', 'public.trove_guard_invitation_code_identity()', 31),
                        ('invitation_code_retirements', 'invitation_code_retirements_no_mutation',
                            'public.trove_reject_invitation_code_retirement_mutation()', 58),
                        ('enrollments', 'enrollment_invitation_code', 'public.trove_guard_enrollment_invitation_code()', 23)
                    ) expected(relation, name, signature, kind)
                    WHERE NOT EXISTS (
                        SELECT FROM pg_catalog.pg_trigger t WHERE t.tgrelid = pg_catalog.to_regclass('public.' || expected.relation)
                            AND t.tgname = expected.name AND t.tgfoid = pg_catalog.to_regprocedure(expected.signature)
                            AND t.tgtype = expected.kind AND t.tgenabled = 'A' AND NOT t.tgisinternal AND t.tgqual IS NULL
                    ) OR pg_catalog.has_function_privilege(current_user, pg_catalog.to_regprocedure(expected.signature), 'EXECUTE')
                )
                AND NOT EXISTS (
                    SELECT 1 FROM pg_catalog.pg_auth_members membership
                    JOIN pg_catalog.pg_roles role ON role.oid = membership.member
                    WHERE role.rolname = current_user
                )
                AND EXISTS (SELECT 1 FROM reachable_roles)
                AND NOT EXISTS (
                    SELECT 1 FROM reachable_roles r
                    WHERE r.rolsuper OR r.rolcreaterole OR r.rolcreatedb OR r.rolreplication OR r.rolbypassrls
                        OR pg_catalog.has_database_privilege(r.oid, current_database(), 'CREATE,TEMPORARY')
                )
                AND NOT EXISTS (
                    SELECT 1 FROM pg_catalog.pg_database d JOIN reachable_roles r ON r.oid = d.datdba
                    WHERE d.datname = current_database()
                )
                AND NOT EXISTS (
                    SELECT 1 FROM pg_catalog.pg_namespace n CROSS JOIN reachable_roles r
                    WHERE n.nspname = 'public'
                        AND (n.nspowner = r.oid
                            OR pg_catalog.has_schema_privilege(r.oid, n.oid, 'CREATE'))
                )
                AND NOT EXISTS (
                    SELECT 1 FROM pg_catalog.pg_class c
                    JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
                    JOIN reachable_roles r ON r.oid = c.relowner
                    WHERE n.nspname = 'public'
                )
                AND NOT EXISTS (
                    SELECT 1 FROM pg_catalog.pg_proc p
                    JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
                    JOIN reachable_roles r ON r.oid = p.proowner
                    WHERE n.nspname = 'public'
                )
                AND NOT EXISTS (
                    SELECT 1 FROM protected_relations p CROSS JOIN reachable_roles r
                    WHERE pg_catalog.has_table_privilege(r.oid, p.oid,
                        CASE WHEN p.relname IN ('_fluent_migrations', 'task_outcome_claims')
                            THEN 'SELECT,INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER,MAINTAIN'
                            -- The serving role may delete people recorded at sign-in.
                            WHEN p.relname = 'researcher_identities' AND NOT cleanup
                            THEN 'UPDATE,TRUNCATE,REFERENCES,TRIGGER,MAINTAIN,'
                                || 'SELECT WITH GRANT OPTION,INSERT WITH GRANT OPTION,DELETE WITH GRANT OPTION'
                            ELSE 'UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER,MAINTAIN,SELECT WITH GRANT OPTION,INSERT WITH GRANT OPTION' END)
                        OR pg_catalog.has_any_column_privilege(r.oid, p.oid,
                            CASE WHEN p.relname IN ('_fluent_migrations', 'task_outcome_claims') THEN 'SELECT,INSERT,UPDATE,REFERENCES'
                                WHEN p.relname IN ('enrollments', 'source_bindings', 'source_installations', 'study_delegations',
                                    'questionnaire_language_approvals', 'task_occurrences', 'authoring_jobs', 'task_observation_derivations',
                                    'team_memberships', 'team_invitations', 'researcher_identities', 'study_grants')
                                THEN 'REFERENCES,SELECT WITH GRANT OPTION,INSERT WITH GRANT OPTION,UPDATE WITH GRANT OPTION'
                                ELSE 'UPDATE,REFERENCES,SELECT WITH GRANT OPTION,INSERT WITH GRANT OPTION' END)
                        OR (p.relname IN ('enrollments', 'source_bindings', 'source_installations', 'study_delegations',
                            'questionnaire_language_approvals', 'task_occurrences', 'task_observation_derivations',
                            'team_memberships', 'team_invitations', 'researcher_identities', 'study_grants') AND EXISTS (
                            SELECT 1 FROM pg_catalog.pg_attribute column_info
                            WHERE column_info.attrelid = p.oid AND column_info.attnum > 0 AND NOT column_info.attisdropped
                                AND column_info.attname <> ALL (CASE p.relname
                                    WHEN 'enrollments'
                                    THEN ARRAY['current_revision', 'state_version', 'ends_at', 'withdrawn_at',
                                        'updated_at', 'task_closure_base']::name[]
                                    WHEN 'task_occurrences'
                                    THEN ARRAY['invalidated_version', 'invalidated_at']::name[]
                                    WHEN 'task_observation_derivations'
                                    THEN ARRAY['source_id']::name[]
                                    WHEN 'questionnaire_language_approvals'
                                    THEN ARRAY['revoked_at', 'revoked_by_issuer', 'revoked_by_subject']::name[]
                                    WHEN 'study_grants'
                                    THEN ARRAY['revoked_at', 'revoked_by_issuer', 'revoked_by_subject']::name[]
                                    WHEN 'team_memberships'
                                    THEN ARRAY['role', 'updated_at', 'version', 'removed_at', 'removed_by_issuer', 'removed_by_subject']::name[]
                                    WHEN 'team_invitations'
                                    THEN ARRAY['revoked_at', 'revoked_by_issuer', 'revoked_by_subject',
                                        'accepted_at', 'accepted_issuer', 'accepted_subject', 'membership_id']::name[]
                                    WHEN 'researcher_identities'
                                    THEN ARRAY['identity_kind', 'identity', 'email', 'display_name', 'last_seen_at']::name[]
                                    ELSE ARRAY['revoked_at']::name[] END)
                                AND pg_catalog.has_column_privilege(r.oid, p.oid, column_info.attnum, 'UPDATE')
                        ))
                        OR (cleanup AND p.relname NOT IN ('audit_events', 'enrollment_consents', 'published_studies',
                            'clinical_recording_attachments', 'task_completions')
                            AND pg_catalog.has_any_column_privilege(r.oid, p.oid, 'SELECT,INSERT,UPDATE'))
                )
                AND (cleanup OR NOT EXISTS (
                    SELECT 1 FROM protected_relations p
                    WHERE p.relname IN ('collection_omissions', 'collection_omission_reasons', 'collection_omission_targets',
                            'team_memberships', 'team_invitations', 'researcher_identities', 'study_grants', 'initial_teams',
                            'invitation_code_retirements')
                        AND (NOT pg_catalog.has_table_privilege(current_user, p.oid, 'SELECT')
                            OR NOT pg_catalog.has_table_privilege(current_user, p.oid, 'INSERT'))
                ))
                -- Removals, revocations and acceptances stay final only while each BEFORE UPDATE row guard is enabled.
                AND (
                    SELECT count(*) FROM protected_relations p
                    JOIN pg_catalog.pg_trigger t ON t.tgrelid = p.oid
                    WHERE p.relname IN ('team_memberships', 'team_invitations', 'study_grants', 'study_delegations')
                        AND t.tgname = p.relname || '_update_guard'
                        AND t.tgfoid = pg_catalog.to_regprocedure('public.trove_guard_' || p.relname || '_update()')
                        AND t.tgenabled IN ('O', 'A') AND NOT t.tgisinternal
                        AND (p.relname <> 'study_delegations' OR t.tgenabled = 'A')
                        AND t.tgtype = 19 AND t.tgqual IS NULL AND t.tgattr::text = '' AND t.tgnargs = 0
                ) = 4
                AND NOT EXISTS (
                    SELECT 1 FROM (VALUES ('team_memberships'), ('team_invitations'), ('study_grants'), ('study_delegations')) guarded(relname)
                    WHERE pg_catalog.has_function_privilege(
                        current_user, pg_catalog.to_regprocedure('public.trove_guard_' || guarded.relname || '_update()'), 'EXECUTE')
                )
                AND EXISTS (
                    SELECT 1 FROM pg_catalog.pg_trigger t
                    WHERE t.tgrelid = 'public.study_delegations'::regclass AND t.tgname = 'study_delegation_insert_guard'
                        AND t.tgfoid = pg_catalog.to_regprocedure('public.trove_guard_study_delegation_insert()')
                        AND t.tgenabled = 'A' AND t.tgtype = 7 AND NOT t.tgisinternal AND t.tgqual IS NULL AND t.tgnargs = 0
                )
                AND NOT pg_catalog.has_function_privilege(current_user, 'public.trove_guard_study_delegation_insert()', 'EXECUTE')
                AND (\(sourceRetirementGuardQuery))
                AND NOT pg_catalog.has_function_privilege(current_user, 'public.trove_check_omission_admission_order()', 'EXECUTE')
                AND NOT pg_catalog.has_function_privilege(current_user, 'public.trove_check_account_attribute_disclosure()', 'EXECUTE')
                AND NOT pg_catalog.has_function_privilege(current_user, 'public.trove_guard_disclosed_observation_id()', 'EXECUTE')
                AND (\(accountAttributePrivilegeQuery))
                AND (\(exportPrivilegeQuery))
                AND (\(taskObservationPrivilegeQuery))
                AND (finalization OR (\(taskObservationChildGuardsQuery)))
                AND NOT EXISTS (
                    SELECT 1 FROM (VALUES
                        ('public.trove_require_task_observation_receipt(uuid, uuid, bigint, text)'),
                        ('public.trove_guard_task_observation_child()')
                    ) finalization(signature)
                    JOIN pg_catalog.pg_proc f ON f.oid = pg_catalog.to_regprocedure(finalization.signature)
                    WHERE f.prosecdef OR pg_catalog.has_function_privilege(current_user, f.oid, 'EXECUTE')
                        OR EXISTS (
                            SELECT 1 FROM pg_catalog.aclexplode(f.proacl) acl
                            WHERE acl.grantee = 0 AND acl.privilege_type = 'EXECUTE'
                        )
                )
                AND pg_catalog.has_table_privilege(current_user, 'public.authoring_jobs', 'SELECT') = (NOT cleanup)
                AND pg_catalog.has_table_privilege(current_user, 'public.authoring_jobs', 'INSERT') = (NOT cleanup)
                -- The runtime role's effective privileges cannot distinguish its own grants from PUBLIC (grantee 0).
                AND NOT EXISTS (
                    SELECT 1 FROM pg_catalog.pg_class c
                    CROSS JOIN LATERAL pg_catalog.aclexplode(c.relacl) acl
                    WHERE c.oid = 'public.authoring_jobs'::regclass AND acl.grantee = 0
                )
                AND NOT EXISTS (
                    SELECT 1 FROM pg_catalog.pg_attribute column_info
                    CROSS JOIN LATERAL pg_catalog.aclexplode(column_info.attacl) acl
                    WHERE column_info.attrelid = 'public.authoring_jobs'::regclass
                        AND column_info.attnum > 0 AND NOT column_info.attisdropped AND acl.grantee = 0
                )
                AND NOT pg_catalog.has_function_privilege(current_user, 'public.trove_guard_authoring_source()', 'EXECUTE')
                AND EXISTS (
                    SELECT 1 FROM pg_catalog.pg_trigger t
                    WHERE t.tgrelid = 'public.authoring_jobs'::regclass AND t.tgname = 'authoring_source_guard'
                        AND t.tgfoid = 'public.trove_guard_authoring_source()'::regprocedure
                        AND t.tgenabled IN ('O', 'A') AND NOT t.tgisinternal
                        AND t.tgtype = 19 AND t.tgqual IS NULL AND t.tgattr::text = ''
                )
                AND (
                    SELECT count(*) FROM pg_catalog.pg_attribute
                    WHERE attrelid = 'public.authoring_jobs'::regclass AND attnum > 0 AND NOT attisdropped
                        AND attname IN ('status', 'source_bytes', 'passages', 'candidate', 'applied_revision', 'attempt', 'lease_until')
                ) = 7
                AND NOT EXISTS (
                    SELECT 1 FROM pg_catalog.pg_attribute column_info CROSS JOIN reachable_roles r
                    WHERE column_info.attrelid = 'public.authoring_jobs'::regclass
                        AND column_info.attnum > 0 AND NOT column_info.attisdropped
                        AND pg_catalog.has_column_privilege(r.oid, column_info.attrelid, column_info.attnum, 'UPDATE')
                            <> (NOT cleanup AND column_info.attname IN (
                                'status', 'source_bytes', 'passages', 'candidate', 'applied_revision', 'attempt', 'lease_until'
                            ))
                )
                AS allowed
            FROM command_role
            """
}


extension DatabaseRuntimePrivileges {
    private static let inferenceQuery: SQLQueryString = """
        inference_tables AS (
            SELECT relation.oid, relation.relname, relation.relacl FROM pg_catalog.pg_class relation
            JOIN pg_catalog.pg_namespace namespace ON namespace.oid = relation.relnamespace
            WHERE namespace.nspname = 'public' AND relation.relkind = 'r'
                AND relation.relname IN (
                    'inference_connections', 'inference_connection_approvals', 'inference_credential_versions',
                    'inference_credential_commands', 'inference_route_registrations', 'inference_connection_check_attempts',
                    'hosted_authoring_attempts', 'hosted_authoring_allowance_limits',
                    'inference_platform_default', 'inference_platform_default_eligibility',
                    'integration_credentials', 'integration_credential_versions', 'integration_credential_assignments'
                )
        ), inference_columns AS (
            SELECT relation.oid, relation.relname, column_info.attnum, column_info.attname, column_info.attacl,
                CASE relation.relname
                    WHEN 'inference_connections' THEN column_info.attname IN (
                        'id', 'group_id', 'label', 'route_id', 'default_revision', 'default_grant_sequence')
                    WHEN 'inference_platform_default' THEN FALSE
                    WHEN 'inference_platform_default_eligibility' THEN column_info.attname IN (
                        'default_revision', 'group_id', 'sequence', 'eligible', 'audit_id')
                    WHEN 'inference_connection_approvals' THEN column_info.attname IN (
                        'id', 'connection_id', 'route_generation', 'route_revision', 'purpose',
                        'evidence_sha256', 'valid_from', 'valid_until', 'principal_scope')
                    WHEN 'inference_credential_commands' THEN column_info.attname IN (
                        'id', 'group_id', 'connection_id', 'operation', 'target_id', 'actor_issuer', 'actor_subject',
                        'request_id', 'revision_id', 'credential_selection_audit_id', 'key_id', 'credential_mac')
                    WHEN 'inference_route_registrations' THEN FALSE
                    WHEN 'hosted_authoring_allowance_limits' THEN FALSE
                    WHEN 'inference_connection_check_attempts' THEN column_info.attname IN (
                        'audit_id', 'credential_id', 'platform_assignment_id', 'platform_version_id', 'credential_selection_audit_id',
                        'route_id', 'route_generation', 'route_revision', 'evidence_sha256',
                        'upstream_allowance_id', 'reserved_at', 'reserved_input', 'reserved_output', 'settlement_digest')
                    WHEN 'hosted_authoring_attempts' THEN column_info.attname IN (
                        'audit_id', 'job_id', 'request_id', 'component_id', 'source_digest', 'passages_digest', 'questionnaire_digest',
                        'previous_review_digest', 'approval_id', 'credential_id', 'platform_assignment_id', 'platform_version_id',
                        'credential_selection_audit_id', 'route_id', 'route_generation',
                        'allowance_id', 'reserved_at', 'reserved_input', 'reserved_output', 'settlement_digest')
                    WHEN 'integration_credentials' THEN column_info.attname IN (
                        'id', 'owner_group_id', 'adapter', 'target', 'target_revision', 'operation', 'label', 'creation_audit_id')
                    WHEN 'integration_credential_versions' THEN column_info.attname IN (
                        'id', 'credential_id', 'secret_resource', 'state', 'key_id', 'credential_mac')
                    WHEN 'integration_credential_assignments' THEN column_info.attname IN ('id', 'credential_id', 'group_id', 'grant_audit_id')
                    WHEN 'inference_credential_versions' THEN column_info.attname IN (
                        'id', 'connection_id', 'secret_resource', 'aws_secret_arn', 'state', 'created_at')
                    ELSE FALSE
                END AS insert_allowed,
                CASE relation.relname
                    WHEN 'inference_connections' THEN column_info.attname IN (
                        'disabled_at', 'platform_assignment_id', 'platform_version_id', 'credential_selection_audit_id')
                    WHEN 'inference_platform_default' THEN column_info.attname IN ('revision', 'route_id', 'route_generation', 'audit_id')
                    WHEN 'inference_platform_default_eligibility' THEN FALSE
                    WHEN 'inference_connection_approvals' THEN column_info.attname = 'revoked_at'
                    WHEN 'inference_credential_commands' THEN column_info.attname = 'receipt'
                    WHEN 'inference_route_registrations' THEN FALSE
                    WHEN 'hosted_authoring_allowance_limits' THEN FALSE
                    WHEN 'inference_connection_check_attempts' THEN column_info.attname IN (
                        'settled_at', 'result', 'measured_input', 'measured_output', 'settlement_digest')
                    WHEN 'hosted_authoring_attempts' THEN column_info.attname IN (
                        'settled_at', 'outcome', 'measured_input', 'measured_output', 'settlement_digest')
                    WHEN 'integration_credentials' THEN column_info.attname = 'revocation_audit_id'
                    WHEN 'integration_credential_versions' THEN
                        column_info.attname IN ('state', 'secret_version', 'secret_arn', 'activation_audit_id', 'retirement_audit_id')
                    WHEN 'integration_credential_assignments' THEN column_info.attname = 'revocation_audit_id'
                    WHEN 'inference_credential_versions' THEN column_info.attname IN (
                        'state', 'secret_version', 'aws_secret_version', 'aws_secret_arn', 'last_four', 'activation_audit_id')
                    ELSE FALSE
                END AS update_allowed
            FROM inference_tables relation
            JOIN pg_catalog.pg_attribute column_info ON column_info.attrelid = relation.oid
            WHERE column_info.attnum > 0 AND NOT column_info.attisdropped
        ), required_guards AS (
            -- Migrations install plain BEFORE triggers. tgtype bits are ROW=1, BEFORE=2,
            -- INSERT=4, DELETE=8, UPDATE=16 and TRUNCATE=32.
            SELECT relation_name, trigger_name, trigger_type,
                pg_catalog.to_regprocedure('public.' || function_name || '()') AS function_oid
            FROM (VALUES
                ('inference_platform_default', 'inference_platform_default_update', 19, 'trove_guard_inference_platform_default'),
                ('inference_platform_default', 'inference_platform_default_preserve', 42, 'trove_preserve_inference_history'),
                ('inference_platform_default_eligibility', 'inference_default_eligibility_insert', 7, 'trove_guard_inference_default_eligibility'),
                ('inference_platform_default_eligibility', 'inference_default_eligibility_preserve', 58, 'trove_preserve_inference_history'),
                ('inference_connections', 'inference_connection_identity', 23, 'trove_guard_inference_connection'),
                ('inference_connections', 'inference_connection_history', 42, 'trove_preserve_inference_history'),
                ('inference_connection_approvals', 'inference_approval_guard', 19, 'trove_guard_inference_approval'),
                ('inference_connection_approvals', 'inference_approval_history', 42, 'trove_preserve_inference_history'),
                ('inference_connection_approvals', 'inference_approval_registration', 7, 'trove_require_inference_approval_registration'),
                ('inference_credential_versions', 'inference_credential_guard', 23, 'trove_guard_inference_credential'),
                ('inference_credential_versions', 'inference_credential_history', 42, 'trove_preserve_inference_history'),
                ('inference_credential_commands', 'inference_credential_command_guard', 23, 'trove_guard_inference_credential_command'),
                ('inference_credential_commands', 'inference_credential_command_history', 42, 'trove_preserve_inference_history'),
                ('inference_route_registrations', 'inference_route_registration_advance', 23, 'trove_guard_inference_route_registration'),
                ('inference_route_registrations', 'inference_route_registration_preserve', 42, 'trove_preserve_inference_history'),
                ('integration_credentials', 'integration_credential_transition', 31, 'trove_guard_integration_credentials'),
                ('integration_credentials', 'integration_credential_truncate', 34, 'trove_guard_integration_credentials'),
                ('integration_credential_versions', 'integration_credential_transition', 31, 'trove_guard_integration_credential_versions'),
                ('integration_credential_versions', 'integration_credential_truncate', 34, 'trove_guard_integration_credential_versions'),
                ('integration_credential_versions', 'integration_credential_rotation', 17, 'trove_guard_integration_credential_versions'),
                ('integration_credential_assignments', 'integration_credential_transition', 31, 'trove_guard_integration_credential_assignments'),
                ('integration_credential_assignments', 'integration_credential_truncate', 34, 'trove_guard_integration_credential_assignments'),
                ('inference_connection_check_attempts', 'inference_check_guard', 23, 'trove_guard_inference_connection_check'),
                ('inference_connection_check_attempts', 'inference_check_history', 42, 'trove_preserve_inference_history'),
                ('inference_connection_check_attempts', 'z_ledger_write', 23, 'trove_guard_inference_ledger'),
                ('hosted_authoring_attempts', 'hosted_authoring_attempt_guard', 31, 'trove_guard_hosted_authoring_attempt'),
                ('hosted_authoring_attempts', 'hosted_authoring_attempt_truncate', 34, 'trove_guard_hosted_authoring_attempt'),
                ('hosted_authoring_attempts', 'z_ledger_write', 23, 'trove_guard_inference_ledger'),
                ('hosted_authoring_allowance_limits', 'hosted_authoring_allowance_lock', 31, 'trove_lock_hosted_authoring_allowance'),
                ('hosted_authoring_allowance_limits', 'hosted_authoring_allowance_truncate', 34, 'trove_lock_hosted_authoring_allowance')
            ) AS guard_definition(relation_name, trigger_name, trigger_type, function_name)
        )
        SELECT (SELECT count(*) FROM inference_tables) = 13
            AND EXISTS (
                SELECT 1 FROM pg_catalog.pg_index audit_index
                WHERE audit_index.indexrelid = pg_catalog.to_regclass('public.audit_events_platform_default_revision')
                    AND audit_index.indrelid = 'public.audit_events'::regclass
                    AND audit_index.indisunique AND audit_index.indisvalid AND audit_index.indisready AND audit_index.indislive
                    AND audit_index.indnatts = 1 AND audit_index.indnkeyatts = 1
                    AND pg_catalog.pg_get_indexdef(audit_index.indexrelid, 1, true) = 'lower(target_id::text)'
                    AND pg_catalog.pg_get_expr(audit_index.indpred, audit_index.indrelid)
                        = '(action = ''inference.platform.default.changed''::text)'
            )
            AND (
                SELECT count(*) FROM inference_columns WHERE relname IN ('inference_connections', 'hosted_authoring_attempts')
                    AND attname IN ('platform_assignment_id', 'platform_version_id', 'credential_selection_audit_id')
            ) = 6
            AND (
                SELECT count(*) FROM inference_columns WHERE relname = 'inference_credential_commands' AND attname = 'credential_selection_audit_id'
            ) = 1
            AND (
                SELECT count(*) FROM inference_columns WHERE relname = 'inference_credential_versions'
                    AND attname IN ('aws_secret_arn', 'aws_secret_version')
            ) = 2
            AND EXISTS (
                SELECT 1 FROM inference_columns
                WHERE relname = 'inference_connection_approvals' AND attname = 'principal_scope'
            )
            AND (
                SELECT count(*) FROM inference_columns
                WHERE relname = 'integration_credential_versions' AND attname IN ('retirement_audit_id', 'key_id', 'credential_mac')
            ) = 3
            AND (
                SELECT count(*) FROM inference_columns WHERE attname = 'upstream_allowance_id'
                    AND relname IN ('inference_route_registrations', 'inference_connection_check_attempts')
            ) = 2
            AND NOT EXISTS (
                SELECT 1 FROM inference_tables relation CROSS JOIN LATERAL pg_catalog.aclexplode(relation.relacl) acl
                WHERE acl.grantee = 0
            )
            AND NOT EXISTS (
                SELECT 1 FROM inference_columns column_info CROSS JOIN LATERAL pg_catalog.aclexplode(column_info.attacl) acl
                WHERE acl.grantee = 0
            )
            AND NOT EXISTS (
                SELECT 1 FROM inference_tables relation
                WHERE pg_catalog.has_table_privilege(current_user, relation.oid,
                    'INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER,MAINTAIN,SELECT WITH GRANT OPTION')
            )
            AND NOT EXISTS (
                SELECT 1 FROM inference_columns column_info
                WHERE pg_catalog.has_column_privilege(current_user, column_info.oid, column_info.attnum, 'SELECT') <> (NOT cleanup)
                    OR pg_catalog.has_column_privilege(current_user, column_info.oid, column_info.attnum, 'INSERT')
                        <> (NOT cleanup AND column_info.insert_allowed)
                    OR pg_catalog.has_column_privilege(current_user, column_info.oid, column_info.attnum, 'UPDATE')
                        <> (NOT cleanup AND column_info.update_allowed)
                    OR pg_catalog.has_column_privilege(current_user, column_info.oid, column_info.attnum,
                        'REFERENCES,SELECT WITH GRANT OPTION,INSERT WITH GRANT OPTION,UPDATE WITH GRANT OPTION')
            )
            AND NOT EXISTS (
                SELECT 1 FROM required_guards guard_trigger
                WHERE NOT EXISTS (
                    SELECT 1 FROM inference_tables relation
                    JOIN pg_catalog.pg_trigger t ON t.tgrelid = relation.oid
                    WHERE relation.relname = guard_trigger.relation_name AND t.tgname = guard_trigger.trigger_name
                        AND t.tgfoid = guard_trigger.function_oid AND t.tgtype = guard_trigger.trigger_type
                        AND t.tgenabled IN ('O', 'A') AND NOT t.tgisinternal
                        AND t.tgqual IS NULL AND t.tgattr::text = '' AND t.tgnargs = 0
                )
            )
            AND NOT EXISTS (
                SELECT 1 FROM (SELECT DISTINCT function_oid FROM required_guards) guard_function
                WHERE pg_catalog.has_function_privilege(current_user, guard_function.function_oid, 'EXECUTE')
            ) AS allowed
        FROM command_role
        """
}

extension DatabaseRuntimePrivileges {
    static func validate(
        on database: any Database, mode: Mode = .serving, taskObservationFinalization: Bool = false
    ) async throws {
        guard let sql = database as? any SQLDatabase else { throw unavailable }
        if sql.dialect.name == "sqlite" {
            guard mode != .taskObservationWorkerDraft, !taskObservationFinalization else { throw unavailable }
            return // Explicit test fixture, never the production configuration.
        }
        guard database is any PostgresDatabase else { throw unavailable }
        do {
            let worker = mode == .taskObservationWorkerDraft
            try await requirePrivateRecoveryGates(on: sql, worker: worker)
            let finalization = taskObservationFinalization || worker
            if finalization {
                try await requireTaskObservationFinalization(on: sql)
                let contract = try await sql.raw("""
                    SELECT current_user = session_user
                        AND ((current_user = 'trove_task_finalization_worker_draft') = \(bind: worker)) AS allowed
                    """)
                    .first()
                guard let contract, try contract.decode(column: "allowed", as: Bool.self) else { throw unavailable }
                if worker {
                    return
                }
            }
            let row = try await sql.raw("""
                WITH command_role AS (
                    SELECT \(bind: mode == .cleanup)::boolean AS cleanup, \(bind: finalization)::boolean AS finalization
                ), \(corePrivilegeQuery)
                """)
                .first()
            guard let row, try row.decode(column: "allowed", as: Bool.self) else { throw unavailable }
            let inference = try await sql.raw("""
                WITH command_role AS (SELECT \(bind: mode == .cleanup)::boolean AS cleanup), \(inferenceQuery)
                """)
                .first()
            guard let inference, try inference.decode(column: "allowed", as: Bool.self) else { throw unavailable }
        } catch {
            throw unavailable
        }
    }
}
