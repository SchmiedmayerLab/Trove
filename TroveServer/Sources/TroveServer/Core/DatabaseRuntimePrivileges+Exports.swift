//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import SQLKit


extension DatabaseRuntimePrivileges {
    static let exportPrivilegeQuery: SQLQueryString = """
        WITH export_grants(name, can_select, can_insert, can_delete, insert_columns, update_columns, cleanup_columns, required_columns) AS (
            VALUES
                ('study_export_jobs', TRUE, TRUE, FALSE, ARRAY[]::text[], ARRAY[]::text[], ARRAY[]::text[], ARRAY[]::text[]),
                ('study_export_files', TRUE, TRUE, FALSE, '{}', '{}', ARRAY['id', 'attempt_id'], '{}'),
                ('study_export_file_members', TRUE, TRUE, FALSE, '{}', '{}', '{}', '{}'),
                ('study_export_index_builds', FALSE, FALSE, FALSE, ARRAY['job_id', 'attempt_id'], '{}', '{}', '{}'),
                ('study_export_capture_builds', FALSE, TRUE, FALSE, '{}', '{}', '{}', '{}'),
                ('study_export_capture_members', TRUE, TRUE, FALSE, '{}', '{}', '{}', '{}'),
                ('study_export_executions', TRUE, FALSE, FALSE, ARRAY['id'], '{}', ARRAY['id', 'attempt_id', 'lease_expires_at'], '{}'),
                ('study_export_attempts', FALSE, FALSE, FALSE, '{}', '{}', ARRAY['job_id', 'attempt_id', 'cleanup_after'], '{}'),
                ('study_export_dispatch', TRUE, TRUE, FALSE, '{}', ARRAY['not_before', 'denied', 'dispatch_version', 'failures'], '{}', '{}'),
                ('browser_export_transfers', TRUE, TRUE, TRUE, '{}', ARRAY['state', 'bytes_sent', 'expires_at', 'token_expires_at'], '{}', ARRAY[
                    'id', 'study_id', 'export_id', 'session_key', 'issuer', 'subject', 'client_id', 'session_id',
                    'token_expires_at', 'capability_hash', 'descriptor', 'state', 'bytes_sent', 'expires_at'
                ]),
                ('browser_export_session_fences', TRUE, TRUE, TRUE, '{}', ARRAY['closed', 'expires_at'], '{}',
                    ARRAY['session_key', 'closed', 'expires_at'])
        ), allowed_tables(name, can_select, can_insert, can_delete, select_columns, insert_columns, update_columns, required_columns) AS (
            SELECT name, NOT cleanup AND can_select, NOT cleanup AND can_insert, NOT cleanup AND can_delete,
                CASE WHEN cleanup THEN cleanup_columns ELSE '{}' END,
                CASE WHEN cleanup THEN '{}' ELSE insert_columns END,
                CASE WHEN cleanup THEN '{}' ELSE update_columns END,
                required_columns || cleanup_columns || insert_columns || update_columns
            FROM export_grants
            UNION ALL
            SELECT * FROM (VALUES
                ('stored_artifacts', TRUE, FALSE, FALSE, ARRAY[]::text[], ARRAY[]::text[],
                    ARRAY['state', 'cleanup_after', 'last_deleted_at'], ARRAY[]::text[]),
                ('audit_events', FALSE, TRUE, FALSE, '{}', '{}', '{}', '{}'),
                ('enrollment_consents', FALSE, FALSE, FALSE, ARRAY['artifact_id'], '{}', '{}', '{}'),
                ('published_studies', FALSE, FALSE, FALSE, ARRAY['artifact_id'], '{}', '{}', '{}'),
                ('clinical_recording_attachments', FALSE, FALSE, FALSE, ARRAY['artifact_id'], '{}', '{}', '{}'),
                ('task_completions', FALSE, FALSE, FALSE, ARRAY['response_artifact_id'], '{}', '{}', '{}')
            ) cleanup_grants WHERE cleanup
        ), allowed_functions(signature, can_execute) AS (
            VALUES
                ('public.trove_claim_study_export(uuid)', NOT cleanup),
                ('public.trove_release_study_export(uuid, uuid)', NOT cleanup),
                ('public.trove_renew_study_export(uuid, uuid)', NOT cleanup),
                ('public.trove_expire_study_export(uuid)', NOT cleanup),
                ('public.trove_seal_study_export_index(uuid, uuid)', NOT cleanup),
                ('public.trove_claim_study_export_cleanup(uuid, uuid)', cleanup),
                ('public.trove_guard_study_export_file()', FALSE),
                ('public.trove_guard_study_export_file_member()', FALSE),
                ('public.trove_guard_study_export_capture()', FALSE),
                ('public.trove_guard_browser_export_expiry()', FALSE)
        )
        SELECT NOT EXISTS (
            SELECT 1 FROM allowed_tables expected
            LEFT JOIN pg_catalog.pg_class c ON c.oid = pg_catalog.to_regclass('public.' || expected.name)
            WHERE c.oid IS NULL OR c.relkind <> 'r'
                OR pg_catalog.has_table_privilege(current_user, c.oid, 'SELECT') <> expected.can_select
                OR pg_catalog.has_table_privilege(current_user, c.oid, 'INSERT') <> expected.can_insert
                OR pg_catalog.has_table_privilege(current_user, c.oid, 'DELETE') <> expected.can_delete
                OR pg_catalog.has_table_privilege(current_user, c.oid,
                    'UPDATE,TRUNCATE,REFERENCES,TRIGGER,MAINTAIN,SELECT WITH GRANT OPTION,INSERT WITH GRANT OPTION,DELETE WITH GRANT OPTION')
                OR pg_catalog.has_any_column_privilege(current_user, c.oid,
                    'REFERENCES,SELECT WITH GRANT OPTION,INSERT WITH GRANT OPTION,UPDATE WITH GRANT OPTION')
                OR EXISTS (
                    SELECT 1 FROM unnest(expected.required_columns || expected.select_columns || expected.update_columns) AS required(name)
                    WHERE NOT EXISTS (
                        SELECT 1 FROM pg_catalog.pg_attribute a
                        WHERE a.attrelid = c.oid AND a.attnum > 0 AND NOT a.attisdropped AND a.attname::text = required.name
                    )
                )
                OR EXISTS (
                    SELECT 1 FROM pg_catalog.pg_attribute a
                    WHERE a.attrelid = c.oid AND a.attnum > 0 AND NOT a.attisdropped
                        AND (
                            pg_catalog.has_column_privilege(current_user, c.oid, a.attnum, 'SELECT')
                                <> (expected.can_select OR a.attname::text = ANY(expected.select_columns))
                            OR pg_catalog.has_column_privilege(current_user, c.oid, a.attnum, 'INSERT')
                                <> (expected.can_insert OR a.attname::text = ANY(expected.insert_columns))
                            OR pg_catalog.has_column_privilege(current_user, c.oid, a.attnum, 'UPDATE')
                                <> (a.attname::text = ANY(expected.update_columns))
                        )
                )
        ) AND NOT EXISTS (
            SELECT 1 FROM allowed_functions expected
            LEFT JOIN pg_catalog.pg_proc p ON p.oid = pg_catalog.to_regprocedure(expected.signature)
            WHERE p.oid IS NULL
                OR pg_catalog.has_function_privilege(current_user, p.oid, 'EXECUTE') <> expected.can_execute
                OR pg_catalog.has_function_privilege(current_user, p.oid, 'EXECUTE WITH GRANT OPTION')
                OR EXISTS (
                    SELECT 1 FROM pg_catalog.aclexplode(COALESCE(p.proacl, pg_catalog.acldefault('f', p.proowner))) acl
                    WHERE acl.grantee = 0 AND acl.privilege_type = 'EXECUTE'
                )
        )
        """
}
