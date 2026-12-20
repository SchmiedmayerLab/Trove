// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import SQLKit


extension DatabaseRuntimePrivileges {
    static let sourceRetirementGuardQuery: SQLQueryString = """
        NOT EXISTS (
            SELECT 1 FROM (VALUES ('source_bindings'), ('source_installations')) source(name)
            CROSS JOIN (VALUES ('_identity', 19), ('_no_removal', 42), ('_retirement_insert', 7)) guard(suffix, kind)
            WHERE NOT EXISTS (
                SELECT 1 FROM pg_catalog.pg_trigger t
                WHERE t.tgrelid = pg_catalog.to_regclass('public.' || source.name)
                    AND t.tgname = source.name || guard.suffix
                    AND t.tgfoid = pg_catalog.to_regprocedure('public.' || CASE WHEN guard.kind = 7
                        THEN source.name || guard.suffix ELSE 'trove_protect_' || source.name END || '()')
                    AND t.tgenabled = 'A' AND t.tgtype = guard.kind AND NOT t.tgisinternal AND t.tgqual IS NULL AND t.tgnargs = 0
            ) OR pg_catalog.has_function_privilege(current_user, pg_catalog.to_regprocedure('public.' || CASE WHEN guard.kind = 7
                THEN source.name || guard.suffix ELSE 'trove_protect_' || source.name END || '()'), 'EXECUTE')
        )
        AND NOT EXISTS (
            SELECT FROM (VALUES ('source_bindings'), ('source_installations')) source(name)
            WHERE NOT EXISTS (
                SELECT FROM pg_catalog.pg_trigger t
                JOIN pg_catalog.pg_constraint c ON c.oid = t.tgconstraint
                WHERE t.tgrelid = pg_catalog.to_regclass('public.' || source.name)
                    AND t.tgname = source.name || '_retirement_commit'
                    AND t.tgfoid = pg_catalog.to_regprocedure('public.trove_recovery_source_retirement_commit()')
                    AND t.tgenabled = 'A' AND t.tgtype = 21 AND NOT t.tgisinternal AND t.tgqual IS NULL
                    AND t.tgattr::text = '' AND t.tgnargs = 0 AND t.tgdeferrable AND t.tginitdeferred
                    AND c.contype = 't' AND c.conrelid = t.tgrelid AND c.condeferrable AND c.condeferred
            )
        )
        """
}
