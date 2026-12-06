// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import SQLKit


extension CollectionOmissionStore {
    /// Admission guards take row and study locks and then read the data committed before those locks.
    static func admissionTransaction<Value: Sendable>(
        on database: any Database, _ operation: @escaping @Sendable (any Database) async throws -> Value
    ) async throws -> Value {
        try await database.transaction { transaction in
            guard let sql = transaction as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
            if sql.dialect.name == "postgresql" {
                try await sql.raw("SET TRANSACTION ISOLATION LEVEL READ COMMITTED").run()
            }
            return try await operation(transaction)
        }
    }
}
