//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Fluent
import Foundation
import SQLKit


/// Locks of teams for writers, and the transaction isolation of checks on the transaction of an effect. A writer locks
/// the team row before it reads or changes the team's memberships.
enum TeamRows {
    /// Locks the team row for the rest of the transaction; nil when the team does not exist.
    static func lock(_ id: UUID, on transaction: any Database) async throws -> Group? {
        guard transaction.inTransaction else { throw AuditError.transactionRequired }
        guard let sql = transaction as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
        if sql.dialect.name == "sqlite" {
            // SQLite has no row-level FOR UPDATE; acquire its writer lock before reading.
            try await sql.raw("UPDATE groups SET id = id WHERE id = \(bind: id)").run()
        } else {
            try await requireReadCommitted(on: sql)
            _ = try await sql.raw("SELECT id FROM groups WHERE id = \(bind: id) FOR UPDATE").first()
        }
        return try await Group.find(id, on: transaction)
    }

    /// Makes each statement of a PostgreSQL transaction see the rows that earlier writers committed while it waited
    /// for a lock. Must be the transaction's first statement; SQLite serializes writers instead.
    static func useReadCommitted(on transaction: any Database) async throws {
        guard let sql = transaction as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
        if sql.dialect.name != "sqlite" {
            try await sql.raw("SET TRANSACTION ISOLATION LEVEL READ COMMITTED").run()
        }
    }

    /// Fails closed when a recheck on an effect's PostgreSQL transaction would read a snapshot older than the locks the
    /// transaction holds. Reads outside a transaction and on SQLite need no check.
    static func requireReadCommittedRecheck(on database: any Database) async throws {
        guard database.inTransaction, let sql = database as? any SQLDatabase, sql.dialect.name != "sqlite" else {
            return
        }
        try await requireReadCommitted(on: sql)
    }

    /// Fails closed when a PostgreSQL transaction would read a snapshot older than the locks it holds.
    static func requireReadCommitted(on sql: any SQLDatabase) async throws {
        let row = try await sql.raw("SELECT current_setting('transaction_isolation') AS isolation").first()
        guard try row?.decode(column: "isolation", as: String.self) == "read committed" else {
            throw ServerError(status: .serviceUnavailable, title: "Authorization Unavailable", detail: "Try again later")
        }
    }
}
