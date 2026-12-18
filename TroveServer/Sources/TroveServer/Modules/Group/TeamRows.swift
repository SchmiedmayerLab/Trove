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


/// Locks of teams for writers, and the transaction isolation of checks on the transaction of an effect. Writers of
/// teams, memberships, invitations and study grants, study creation and draft deletion lock the team row first, then
/// invitation rows, then the study row, then membership rows, then study grant rows. An acceptance of invitations locks
/// the team rows in ID order. Inference credential writers also lock the team row first. Draft validation and
/// publication lock a study first and reach the team row only through foreign-key checks, which do not wait for the
/// team lock of these writers.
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
            // Serializes team writers while foreign-key checks from other tables, which take KEY SHARE on the team row,
            // continue. A writer that locks a study first and then inserts a row that references the team does not wait
            // for this lock, so it never deadlocks with a team writer. A rename changes the unique name and holds the
            // row until it commits.
            _ = try await sql.raw("SELECT id FROM groups WHERE id = \(bind: id) FOR NO KEY UPDATE").first()
        }
        return try await Group.find(id, on: transaction)
    }

    /// Locks the study row against deletion for the rest of the transaction. SQLite holds its writer lock already.
    static func lockStudy(_ id: UUID, on transaction: any Database) async throws {
        guard transaction.inTransaction else { throw AuditError.transactionRequired }
        guard let sql = transaction as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
        if sql.dialect.name != "sqlite" {
            _ = try await sql.raw("SELECT id FROM studies WHERE id = \(bind: id) FOR KEY SHARE").first()
        }
    }

    /// Makes each statement of a PostgreSQL transaction see the rows that earlier writers committed while it waited
    /// for a lock. Must be the transaction's first statement; SQLite serializes writers instead.
    static func useReadCommitted(on transaction: any Database) async throws {
        guard let sql = transaction as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
        if sql.dialect.name != "sqlite" {
            try await sql.raw("SET TRANSACTION ISOLATION LEVEL READ COMMITTED").run()
        }
    }

    /// The database's current time, but not earlier than `column` of the row, so that a change never precedes the row
    /// it changes when clocks of replicas or connections differ.
    static func now(notBefore column: String, on sql: any SQLDatabase) -> SQLQueryString {
        if sql.dialect.name == "sqlite" {
            // Fluent stores SQLite dates as seconds since 1970.
            return "max((julianday('now') - 2440587.5) * 86400.0, \(unsafeRaw: column))"
        }
        return "GREATEST(clock_timestamp(), \(unsafeRaw: column))"
    }

    /// The database's current time as a value, so that times compared in one transaction come from one clock.
    static func currentTime(on sql: any SQLDatabase) async throws -> Date {
        let row = try await sql.raw("SELECT \(now(on: sql)) AS now").first()
        guard let now = try row?.decode(column: "now", as: Date.self) else { throw ServerError.unexpectedError }
        return now
    }

    /// The database's current time.
    static func now(on sql: any SQLDatabase) -> SQLQueryString {
        sql.dialect.name == "sqlite" ? "((julianday('now') - 2440587.5) * 86400.0)" : "clock_timestamp()"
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
