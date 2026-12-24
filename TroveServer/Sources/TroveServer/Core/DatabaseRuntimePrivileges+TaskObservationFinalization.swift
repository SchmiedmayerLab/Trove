// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import SQLKit


extension DatabaseRuntimePrivileges {
    /// The derivation table of a database created without finalization keeps every event binding closed.
    static let taskObservationFinalizationClosed: SQLQueryString = """
        SELECT EXISTS (
            SELECT 1 FROM pg_catalog.pg_constraint c
            WHERE c.conrelid = pg_catalog.to_regclass('public.task_observation_derivations')
                AND c.conname = 'task_observation_finalization_closed' AND c.contype = 'c' AND c.convalidated
                AND pg_catalog.pg_get_expr(c.conbin, c.conrelid) = '(clinical_event_id IS NULL)'
        )
        """

    /// No finalization routine or trigger exists.
    static let taskObservationFinalizationAbsent: SQLQueryString = """
        SELECT NOT EXISTS (
            SELECT 1 FROM pg_catalog.pg_proc f JOIN pg_catalog.pg_namespace n ON n.oid = f.pronamespace
            WHERE n.nspname = 'public' AND f.proname IN (
                'trove_require_task_observation_receipt', 'trove_guard_task_observation_child',
                'trove_bind_task_observation_header', 'trove_guard_task_observation_header_binding',
                'trove_require_task_observation_header_custody', 'trove_fence_task_observation_audit',
                'trove_lock_task_observation_write_draft', 'trove_require_task_observation_policy_draft',
                'trove_write_task_observation_draft', 'trove_require_task_observation_graph_draft',
                'trove_check_task_observation_finalization'
            )
        )
        AND NOT EXISTS (
            SELECT 1 FROM pg_catalog.pg_trigger
            WHERE tgname IN ('task_observation_child_admission', 'task_observation_header_binding',
                'task_observation_header_custody', 'task_observation_audit_admission', 'task_observation_graph_custody')
        )
        """
}

extension DatabaseRuntimePrivileges {
    static func requireTaskObservationFinalization(on sql: any SQLDatabase) async throws {
        let verifier = try await sql.raw("""
            SELECT EXISTS (
                SELECT 1
                FROM pg_catalog.pg_proc p
                JOIN pg_catalog.pg_database d ON d.datname = pg_catalog.current_database()
                JOIN pg_catalog.pg_language l ON l.oid = p.prolang
                WHERE p.oid = pg_catalog.to_regprocedure('public.trove_check_task_observation_finalization()')
                    AND p.proowner = d.datdba AND p.prokind = 'f' AND NOT p.prosecdef
                    AND p.prorettype = 'pg_catalog.bool'::pg_catalog.regtype AND NOT p.proretset
                    AND p.provolatile = 's' AND l.lanname = 'sql' AND p.proconfig = ARRAY['search_path=pg_catalog']
                    AND pg_catalog.encode(pg_catalog.sha256(pg_catalog.convert_to(p.prosrc, 'UTF8')), 'hex')
                        = '1054782e702afbe8d0c1e61681876da96838a15effe9b95a3c402624ef01efc7'
            ) AS allowed
            """)
            .first()
        guard let verifier, try verifier.decode(column: "allowed", as: Bool.self) else { throw unavailable }

        // Run a separate statement so PostgreSQL cannot evaluate an unreviewed routine before the catalog check.
        let contract = try await sql.raw("SELECT public.trove_check_task_observation_finalization() AS allowed").first()
        guard let contract, try contract.decode(column: "allowed", as: Bool.self) else { throw unavailable }
    }
}
