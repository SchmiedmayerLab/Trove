// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import FluentPostgresDriver
import FluentSQLiteDriver
import Foundation
import SQLKit
import Testing
@testable import TroveServer


/// Writes inference attempts at past times, which the ledger's own triggers refuse.
enum LedgerFixtures {
    struct Attempt: Sendable {
        let id = UUID()
        let proof = LedgerSettlementProof()
        var allowance = UUID().uuidString
        var reservedAt: Int
        var settledAt: Int?
        var outcome: String?
        var input: Int?
        var output: Int?
    }

    static let reservedInput = 1000
    static let reservedOutput = 100
    static let limit = 10_000

    /// Moves every reservation of the table into the past.
    static func backdate(_ table: String, by seconds: Int, on database: any Database) async throws {
        try await withoutTriggers(of: table, on: database) { sql in
            try await sql.raw("UPDATE \(ident: table) SET reserved_at = reserved_at - \(literal: seconds)").run()
        }
    }

    static func insertHosted(_ attempt: Attempt, on database: any Database) async throws {
        let digest = String(repeating: "a", count: 64)
        try await insertLimit(attempt.allowance, on: database)
        try await withoutTriggers(of: "hosted_authoring_attempts", on: database) { sql in
            try await sql.raw("""
                INSERT INTO hosted_authoring_attempts (audit_id, job_id, request_id, component_id, source_digest, passages_digest,
                    questionnaire_digest, approval_id, credential_id, route_id, route_generation, allowance_id, reserved_at,
                    reserved_input, reserved_output, settlement_digest, settled_at, outcome, measured_input, measured_output)
                VALUES (\(bind: attempt.id), \(bind: UUID()), \(bind: UUID()), \(bind: UUID()), \(bind: digest), \(bind: digest),
                    \(bind: digest), \(bind: UUID()), \(bind: UUID()), 'fixture', 1, \(bind: attempt.allowance), \(bind: attempt.reservedAt),
                    \(literal: reservedInput), \(literal: reservedOutput), \(bind: attempt.proof.digest), \(bind: attempt.settledAt),
                    \(bind: attempt.outcome), \(bind: attempt.input), \(bind: attempt.output))
                """)
                .run()
        }
    }

    static func insertCheck(_ attempt: Attempt, on database: any Database) async throws {
        try await insertLimit(attempt.allowance, on: database)
        try await withoutTriggers(of: "inference_connection_check_attempts", on: database) { sql in
            try await sql.raw("""
                INSERT INTO inference_connection_check_attempts (audit_id, credential_id, route_id, route_generation, route_revision,
                    evidence_sha256, upstream_allowance_id, reserved_at, reserved_input, reserved_output, settlement_digest,
                    settled_at, result, measured_input, measured_output)
                VALUES (\(bind: attempt.id), \(bind: UUID()), 'fixture', 1, 'reviewed', \(bind: String(repeating: "a", count: 64)),
                    \(bind: attempt.allowance), \(bind: attempt.reservedAt), \(literal: InferenceConnectionCheck.inputTokenLimit),
                    \(literal: InferenceConnectionCheck.outputTokenLimit), \(bind: attempt.proof.digest), \(bind: attempt.settledAt),
                    \(bind: attempt.outcome), \(bind: attempt.input), \(bind: attempt.output))
                """)
                .run()
        }
    }

    /// The input tokens that the ledger charges to the allowance on the UTC day that starts at `day`.
    static func chargedInput(_ allowance: String, day: Int, on database: any Database) async throws -> Int {
        let sql = try #require(database as? any SQLDatabase)
        var free = 0..<(limit + 1)
        while free.count > 1 {
            let middle = (free.lowerBound + free.upperBound) / 2
            let capacity = InferenceLedgerSchema.hasCapacity(
                allowance: "\(bind: allowance)", day: "\(literal: day)", input: "\(literal: middle)", output: "0"
            )
            let row = try #require(try await sql.raw("SELECT \(capacity) AS fits").first())
            free = try row.decode(column: "fits", as: Bool.self) ? middle..<free.upperBound : free.lowerBound..<middle
        }
        return limit - free.lowerBound
    }

    private static func insertLimit(_ allowance: String, on database: any Database) async throws {
        let sql = try #require(database as? any SQLDatabase)
        try await sql.raw("""
            INSERT INTO hosted_authoring_allowance_limits (id, daily_input, daily_output)
            VALUES (\(bind: allowance), \(literal: limit), \(literal: limit)) ON CONFLICT (id) DO NOTHING
            """)
            .run()
    }

    private static func withoutTriggers(
        of table: String, on database: any Database, _ write: @escaping @Sendable (any SQLDatabase) async throws -> Void
    ) async throws {
        guard let sqlite = database as? any SQLiteDatabase else {
            try await database.transaction { transaction in
                let sql = try #require(transaction as? any SQLDatabase)
                try await sql.raw("SET LOCAL session_replication_role = 'replica'").run()
                try await write(sql)
            }
            return
        }
        // SQLite cannot suspend triggers. Drop and restore them in one transaction, so a failure rolls the removal back.
        // The synthetic rows have no referenced rows, and SQLite changes `foreign_keys` only outside a transaction.
        try await sqlite.withConnection { connection async throws in
            let sql = connection.sql()
            let triggers = try await sql.raw("SELECT name, sql FROM sqlite_master WHERE type = 'trigger' AND tbl_name = \(bind: table)").all()
            try #require(!triggers.isEmpty)
            try await sql.raw("PRAGMA foreign_keys = OFF").run()
            do {
                try await sql.raw("BEGIN IMMEDIATE").run()
                for trigger in triggers {
                    try await sql.raw("DROP TRIGGER \(ident: trigger.decode(column: "name", as: String.self))").run()
                }
                try await write(sql)
                for trigger in triggers {
                    try await sql.raw("\(unsafeRaw: trigger.decode(column: "sql", as: String.self))").run()
                }
                try await sql.raw("COMMIT").run()
            } catch {
                // Without a transaction, such as after a refused BEGIN, there is nothing to roll back.
                try? await sql.raw("ROLLBACK").run()
                try await sql.raw("PRAGMA foreign_keys = ON").run()
                throw error
            }
            try await sql.raw("PRAGMA foreign_keys = ON").run()
        }
    }
}
