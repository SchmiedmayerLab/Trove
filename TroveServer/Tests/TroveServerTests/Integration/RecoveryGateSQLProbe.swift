// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit
import Testing
@testable import TroveServer


/// Operator-only fixture for the PostgreSQL scope protocol. Journal v1 cannot encode study-only restrictions.
/// These synthetic bytes exercise the private SQL foundation without pretending a study deletion is a membership effect.
struct RecoveryGateSQLProbe: Sendable {
    let scopes: RecoveryGateScopes
    let id = UUID()
    private let request = Data([1])

    func gate(
        _ action: String, on sql: any SQLDatabase, gates: RecoveryGateRepository, result: Data? = nil
    ) async throws -> String {
        let row = try #require(try await sql.raw("""
            SELECT public.trove_recovery_gate(
                \(bind: action), \(bind: gates.writer.environmentID), \(bind: gates.writer.datasetGeneration),
                \(bind: gates.databaseEpoch), \(bind: scopes.json)::text::jsonb, \(bind: id), \(bind: request), \(bind: result)
            ) AS status
            """)
            .first())
        let status = try row.decode(column: "status", as: String.self)
        switch status {
        case "ok", "retry", "sealed": return status
        case "pending": throw RecoveryGateError.pending
        case "inactive": throw RecoveryGateError.inactive
        case "missing": throw RecoveryGateError.missingTarget
        default: throw RecoveryGateError.invalid
        }
    }

    func register(
        on gates: RecoveryGateRepository, verify: @escaping @Sendable (any Database) async throws -> Void = { _ in }
    ) async throws {
        try await gates.transaction { transaction, sql in
            if try await gate("register", on: sql, gates: gates) == "ok" {
                try await verify(transaction)
                _ = try await gate("finish_register", on: sql, gates: gates)
            }
        }
    }

    func pendingCount(on gates: RecoveryGateRepository) async throws -> Int {
        let sql = try #require(gates.database as? any SQLDatabase)
        return try await sql.raw("SELECT scope_id FROM recovery_pending WHERE operation_id = \(bind: id)").all().count
    }

    func confirmFixture(on gates: RecoveryGateRepository) async throws {
        let dispatch = UUID()
        let digest = Data(repeating: 1, count: 32)
        for action in ["start", "finish"] {
            try await gates.transaction { _, sql in
                let row = try #require(try await sql.raw("""
                    SELECT public.trove_recovery_candidate(
                        \(bind: action), \(bind: gates.writer.environmentID), \(bind: gates.writer.datasetGeneration),
                        \(bind: gates.databaseEpoch), \(bind: scopes.json)::text::jsonb, \(bind: id), \(bind: request),
                        1, \(bind: digest), \(bind: dispatch), \(bind: digest)
                    ) AS status
                    """)
                    .first())
                let expected = action == "start" ? "create" : "ok"
                try #require(try row.decode(column: "status", as: String.self) == expected)
            }
        }
    }
}
