// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import SQLKit


extension DatabaseRuntimePrivileges {
    /// Source and installation revocations stay final only while every guard on their tables is enabled.
    static let sourceRevocationGuardQuery: SQLQueryString = """
        NOT EXISTS (
            SELECT 1 FROM (VALUES ('source_bindings'), ('source_installations')) source(name)
            CROSS JOIN LATERAL (VALUES
                ('_identity', 'trove_protect_' || source.name, 19),
                ('_no_removal', 'trove_protect_' || source.name, 42),
                ('_insert_guard', 'trove_guard_' || source.name || '_insert', 7)
            ) guard(suffix, routine, kind)
            WHERE NOT EXISTS (
                SELECT 1 FROM pg_catalog.pg_trigger t
                WHERE t.tgrelid = pg_catalog.to_regclass('public.' || source.name)
                    AND t.tgname = source.name || guard.suffix
                    AND t.tgfoid = pg_catalog.to_regprocedure('public.' || guard.routine || '()')
                    AND t.tgenabled = 'A' AND t.tgtype = guard.kind AND NOT t.tgisinternal AND t.tgqual IS NULL AND t.tgnargs = 0
            ) OR pg_catalog.has_function_privilege(
                current_user, pg_catalog.to_regprocedure('public.' || guard.routine || '()'), 'EXECUTE')
        )
        """
}
