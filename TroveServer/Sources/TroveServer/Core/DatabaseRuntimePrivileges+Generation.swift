//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import SQLKit


extension DatabaseRuntimePrivileges {
    /// Both runtime logins read the database generation; only the schema owner writes it.
    static let databaseGenerationPrivilegeQuery: SQLQueryString = """
        SELECT pg_catalog.has_table_privilege(current_user, 'public.database_generation', 'SELECT')
            AND NOT pg_catalog.has_table_privilege(current_user, 'public.database_generation',
                'INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER,MAINTAIN,SELECT WITH GRANT OPTION')
            AND NOT pg_catalog.has_any_column_privilege(current_user, 'public.database_generation',
                'INSERT,UPDATE,REFERENCES,SELECT WITH GRANT OPTION')
        """
}
