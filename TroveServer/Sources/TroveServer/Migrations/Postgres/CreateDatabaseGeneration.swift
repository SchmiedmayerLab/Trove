//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Fluent
import SQLKit


/// The generation of the data, as `DatabaseGeneration` describes. The table holds at most one row, and a new schema holds
/// none: only `restore reconcile` writes it.
struct CreateDatabaseGeneration: AsyncMigration {
    func prepare(on database: any Database) async throws {
        try await database.transaction { transaction in
            guard let sql = transaction as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
            try await sql.raw("CREATE TABLE database_generation (id UUID PRIMARY KEY NOT NULL)").run()
            // Every row has the same key in this index, so a second row is a duplicate.
            try await sql.raw("CREATE UNIQUE INDEX database_generation_single_row ON database_generation ((1))").run()
        }
    }

    func revert(on database: any Database) async throws {
        try await database.schema("database_generation").delete()
    }
}
