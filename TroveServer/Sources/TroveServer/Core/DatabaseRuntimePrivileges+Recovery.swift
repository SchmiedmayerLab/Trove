// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import SQLKit


extension DatabaseRuntimePrivileges {
    private static let recoveryGatePrivileges: SQLQueryString = """
            WITH tables AS (
                SELECT c.oid, c.relowner FROM pg_catalog.pg_class c
                WHERE c.relnamespace = 'public'::regnamespace AND c.relkind = 'r'
                    AND c.relname IN ('recovery_environment', 'recovery_scopes', 'recovery_operations',
                        'recovery_pending', 'recovery_writer_attempts', 'recovery_study_identities',
                        'recovery_reservation_winners', 'recovery_browser_transfers')
            ), functions AS (
                SELECT p.* FROM pg_catalog.pg_proc p WHERE p.pronamespace = 'public'::regnamespace
                    AND p.proname IN ('trove_recovery_inactive', 'trove_recovery_environment', 'trove_recovery_gate',
                        'trove_recovery_candidate', 'trove_recovery_study_ownership', 'trove_recovery_study_identity_history',
                        'trove_recovery_artifact_retirement', 'trove_recovery_source_retirement_commit', 'trove_recovery_browser_commit')
            ), expected_functions(signature) AS (
                VALUES
                    ('public.trove_recovery_inactive()'),
                    ('public.trove_recovery_environment(text,uuid,uuid,bigint,bigint)'),
                    ('public.trove_recovery_gate(text,uuid,uuid,bigint,jsonb,uuid,bytea,bytea)'),
                    ('public.trove_recovery_candidate(text,uuid,uuid,bigint,jsonb,uuid,bytea,bigint,bytea,uuid,bytea)'),
                    ('public.trove_recovery_study_ownership()'),
                    ('public.trove_recovery_study_identity_history()'),
                    ('public.trove_recovery_artifact_retirement()'),
                    ('public.trove_recovery_source_retirement_commit()'),
                    ('public.trove_recovery_browser_commit()')
            )
            SELECT (SELECT count(*) FROM tables) = 8
                AND (SELECT count(*) FROM functions) = 9
                AND (SELECT count(*) FROM pg_catalog.pg_trigger t
                    WHERE (t.tgrelid, t.tgname) IN (
                        ('public.browser_export_transfers'::regclass, 'browser_transfer_commit'),
                        ('public.browser_export_session_fences'::regclass, 'browser_session_commit'))
                        AND t.tgfoid = pg_catalog.to_regprocedure('public.trove_recovery_browser_commit()')
                        AND t.tgenabled = 'A' AND t.tgtype = 29 AND NOT t.tgisinternal
                        AND t.tgdeferrable AND t.tginitdeferred AND t.tgqual IS NULL AND t.tgattr::text = '' AND t.tgnargs = 0) = 2
                AND NOT EXISTS (
                    SELECT FROM expected_functions e WHERE NOT EXISTS (
                        SELECT FROM functions f WHERE f.oid = pg_catalog.to_regprocedure(e.signature)
                    )
                )
                AND EXISTS (
                    SELECT FROM pg_catalog.pg_trigger t
                    WHERE t.tgrelid = 'public.studies'::regclass AND t.tgname = 'recovery_study_ownership'
                        AND t.tgfoid = pg_catalog.to_regprocedure('public.trove_recovery_study_ownership()')
                        AND t.tgenabled = 'A' AND t.tgtype = 21 AND NOT t.tgisinternal
                        AND t.tgqual IS NULL AND t.tgattr::text = '' AND t.tgnargs = 0
                )
                AND EXISTS (
                    SELECT FROM pg_catalog.pg_trigger t
                    WHERE t.tgrelid = 'public.recovery_study_identities'::regclass AND t.tgname = 'recovery_study_identity_no_mutation'
                        AND t.tgfoid = pg_catalog.to_regprocedure('public.trove_recovery_study_identity_history()')
                        AND t.tgenabled = 'A' AND t.tgtype = 58 AND NOT t.tgisinternal
                        AND t.tgqual IS NULL AND t.tgattr::text = '' AND t.tgnargs = 0
                )
                AND EXISTS (
                    SELECT FROM pg_catalog.pg_trigger t
                    WHERE t.tgrelid = 'public.stored_artifacts'::regclass AND t.tgname = 'recovery_artifact_retirement'
                        AND t.tgfoid = pg_catalog.to_regprocedure('public.trove_recovery_artifact_retirement()')
                        AND t.tgenabled = 'A' AND t.tgtype = 31 AND NOT t.tgisinternal
                        AND t.tgqual IS NULL AND t.tgattr::text = '' AND t.tgnargs = 0
                )
                AND EXISTS (
                    SELECT FROM pg_catalog.pg_trigger t
                    WHERE t.tgrelid = 'public.recovery_reservation_winners'::regclass AND t.tgname = 'recovery_winner_no_mutation'
                        AND t.tgfoid = pg_catalog.to_regprocedure('public.trove_recovery_study_identity_history()')
                        AND t.tgenabled = 'A' AND t.tgtype = 58 AND NOT t.tgisinternal
                        AND t.tgqual IS NULL AND t.tgattr::text = '' AND t.tgnargs = 0
                )
                AND NOT EXISTS (
                    SELECT FROM tables t WHERE pg_catalog.has_table_privilege(current_user, t.oid,
                        'SELECT,INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER,MAINTAIN')
                        OR pg_catalog.has_any_column_privilege(current_user, t.oid, 'SELECT,INSERT,UPDATE,REFERENCES')
                )
                AND NOT EXISTS (
                    SELECT FROM functions f
                    WHERE pg_catalog.has_function_privilege(current_user, f.oid, 'EXECUTE')
                        <> (f.proname = 'trove_recovery_inactive' AND current_user <> 'trove_task_finalization_worker_draft')
                        OR pg_catalog.has_function_privilege(current_user, f.oid, 'EXECUTE WITH GRANT OPTION')
                        OR EXISTS (
                            SELECT FROM pg_catalog.aclexplode(coalesce(f.proacl, pg_catalog.acldefault('f', f.proowner))) a
                            WHERE a.grantee = 0 AND a.privilege_type = 'EXECUTE'
                        )
                        OR f.prokind <> 'f' OR NOT f.prosecdef OR f.proconfig IS DISTINCT FROM ARRAY['search_path=pg_catalog']
                        OR EXISTS (SELECT FROM tables t WHERE t.relowner <> f.proowner)
                ) AS allowed
        """

    /// Validate the protected probe before calling it. A fenced or unactivated environment also requires reconciliation.
    static func requirePrivateRecoveryGates(on sql: any SQLDatabase, worker: Bool) async throws {
        let row = try await sql.raw(recoveryGatePrivileges).first()
        guard let row, try row.decode(column: "allowed", as: Bool.self) else { throw unavailable }
        if !worker {
            let state = try await sql.raw("SELECT public.trove_recovery_inactive() AS inactive").first()
            guard let state, try state.decode(column: "inactive", as: Bool.self) else { throw unavailable }
        }
    }
}
