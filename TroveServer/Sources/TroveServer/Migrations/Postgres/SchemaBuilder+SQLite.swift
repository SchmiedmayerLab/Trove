//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Fluent
import FluentSQL
import SQLKit


private struct SQLitePrimaryKeySchemaDelegate: SQLConverterDelegate {
    func customDataType(_ dataType: DatabaseSchema.DataType) -> (any SQLExpression)? {
        switch dataType {
        case .datetime: SQLRaw("REAL")
        case .int64: SQLRaw("INTEGER")
        default: nil
        }
    }
}


extension SchemaBuilder {
    /// In SQLite the declared primary key must be the only row identity available to REPLACE.
    func createWithoutSQLiteRowID(on sql: any SQLDatabase) async throws {
        if sql.dialect.name == "sqlite" {
            let table = SQLSchemaConverter(delegate: SQLitePrimaryKeySchemaDelegate()).convert(schema)
            try await sql.raw("\(table) WITHOUT ROWID").run()
        } else {
            try await create()
        }
    }
}
