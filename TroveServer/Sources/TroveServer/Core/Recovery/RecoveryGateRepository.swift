// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit


/// SQL-only transaction bodies. Do not dispatch external work from an effect, preflight or decision.
struct RecoveryGateRepository: Sendable {
    enum Transition: Sendable {
        case bootstrap
        case activate
        case fence
        case replace(epoch: UInt64)
    }

    let writer: RecoveryJournalBinding
    let database: any Database
    let attemptPool: RecoveryGateAttemptPool?

    var databaseEpoch: Int64 {
        get throws {
            guard let epoch = Int64(exactly: writer.writerEpoch), epoch > 0 else { throw RecoveryGateError.invalid }
            return epoch
        }
    }

    init(writer: RecoveryJournalBinding, database: any Database, attemptPool: RecoveryGateAttemptPool? = nil) {
        self.writer = writer
        self.database = database
        self.attemptPool = attemptPool
    }

    static func transaction<Value: Sendable>(
        on database: any Database,
        _ body: @escaping @Sendable (any Database, any SQLDatabase) async throws -> Value
    ) async throws -> Value {
        guard !database.inTransaction else { throw RecoveryGateError.invalid }
        return try await database.transaction { connection in
            guard let sql = connection as? any SQLDatabase, sql.dialect.name == "postgresql" else {
                throw RecoveryGateError.unsupportedDatabase
            }
            try await sql.raw("SET TRANSACTION ISOLATION LEVEL READ COMMITTED").run()
            return try await body(connection, sql)
        }
    }

    /// Operator only. Bootstrap and replacement leave admission closed until independent reconciliation.
    func transition(_ transition: Transition) async throws {
        let action: String
        var replacement = writer.writerEpoch
        switch transition {
        case .bootstrap: action = "bootstrap"
        case .activate: action = "activate"
        case .fence: action = "fence"
        case .replace(let epoch):
            action = "replace"
            replacement = epoch
        }
        guard let next = Int64(exactly: replacement), next > 0 else { throw RecoveryGateError.invalid }
        try await transaction { _, sql in
            let row = try await sql.raw("""
                SELECT public.trove_recovery_environment(
                    \(bind: action), \(bind: writer.environmentID), \(bind: writer.datasetGeneration),
                    \(bind: databaseEpoch), \(bind: next)
                ) AS allowed
                """)
                .first()
            guard let row, try row.decode(column: "allowed", as: Bool.self) else { throw RecoveryGateError.inactive }
        }
    }

    func effect<Value: Sendable>(
        _ scopes: RecoveryGateScopes,
        perform: @escaping @Sendable (any Database) async throws -> Value
    ) async throws -> Value {
        try await transaction { connection, sql in
            try await gate("effect", scopes: scopes, on: sql)
            let value = try await perform(connection)
            try await gate("finish_effect", scopes: scopes, on: sql)
            return value
        }
    }

    /// Revalidate the complete dependency set before commit. A failed verification rolls back every pending row.
    func register(
        _ operation: RecoveryGateOperation,
        verify: @escaping @Sendable (any Database) async throws -> Void
    ) async throws -> RecoveryGateRecord {
        try operation.request.requireResultCapacity()
        // Reserve space for the complete envelope at any sequence the database can assign.
        let largestReservation = try operation.reservation(binding: writer, sequence: UInt64(Int64.max))
        _ = try RecoveryJournalEncoding.encode(largestReservation)
        return try await transaction { connection, sql in
            if try await gate("register", scopes: operation.scopes, on: sql, operation: operation) == "ok" {
                try await verify(connection)
                try await gate("finish_register", scopes: operation.scopes, on: sql, operation: operation)
            }
            return try await load(operation.id, on: sql)
        }
    }

    func record(_ id: UUID) async throws -> RecoveryGateRecord {
        try await transaction { _, sql in try await load(id, on: sql) }
    }

    /// The caller reauthorizes and verifies closure. A restriction commits its effect, audit and typed result together.
    /// Rejected and unchanged outcomes discard the callback's writes before recording the decision.
    func decide(
        _ reservation: RecoveryJournalReservation,
        perform: @escaping @Sendable (any Database) async throws -> RecoveryJournalResult.Outcome
    ) async throws -> RecoveryJournalResult {
        try await commitDecision(reservation, claim: "claim", finalize: "decide") { connection in
            (try RecoveryJournalResult(reservation: reservation, outcome: await perform(connection)), ())
        }.0
    }

    /// An absent dependency cannot authorize a mutation. Only the exact rejected journal result is admissible.
    func rejectMissing(_ reservation: RecoveryJournalReservation, result: RecoveryJournalResult) async throws {
        try result.validate(reservation: reservation)
        guard result.outcome == .rejected else { throw RecoveryGateError.invalid }
        _ = try await commitDecision(reservation, claim: "claim_missing", finalize: "decide_missing") { _ in (result, ()) }
    }

    func decideMembership(
        _ reservation: RecoveryJournalReservation,
        perform: @escaping @Sendable (any Database) async throws -> (RecoveryJournalResult.Outcome, TeamMemberRecord?)
    ) async throws -> (RecoveryJournalResult, TeamMemberRecord?) {
        try await commitDecision(reservation, claim: "claim", finalize: "decide") { connection in
            let (outcome, member) = try await perform(connection)
            return (try RecoveryJournalResult(reservation: reservation, outcome: outcome), member)
        }
    }

    private func commitDecision<Value: Sendable>(
        _ reservation: RecoveryJournalReservation,
        claim: String,
        finalize: String,
        perform: @escaping @Sendable (any Database) async throws -> (RecoveryJournalResult, Value)
    ) async throws -> (RecoveryJournalResult, Value) {
        let operation = try boundOperation(reservation)
        return try await transaction { connection, sql in
            try await gate(claim, scopes: operation.scopes, on: sql, operation: operation)
            guard try await load(operation.id, on: sql).reservation == reservation else { throw RecoveryGateError.mismatch }
            // Keep the claim and operation locks outside the callback's rollback boundary.
            try await sql.raw("SAVEPOINT recovery_decision").run()
            let (result, value) = try await perform(connection)
            try result.validate(reservation: reservation)
            if result.outcome == .rejected || result.outcome == .unchanged {
                try await sql.raw("ROLLBACK TO SAVEPOINT recovery_decision").run()
            }
            try await sql.raw("RELEASE SAVEPOINT recovery_decision").run()
            guard try await sql.raw("""
                SELECT 1 FROM public.recovery_operations WHERE operation_id = \(bind: operation.id)
                    AND retired_artifact_id IS NOT DISTINCT FROM \(bind: result.retiredArtifactID(in: operation.request))
                """)
                .all().count == 1 else { throw RecoveryGateError.mismatch }
            try await gate(finalize, scopes: operation.scopes, on: sql, operation: operation, result: RecoveryJournalEncoding.encode(result))
            return (result, value)
        }
    }

    /// Call only after independently reading and verifying the stored result against its reservation.
    func seal(_ reservation: RecoveryJournalReservation, verifiedResult: RecoveryJournalResult) async throws {
        let _: Void? = try await seal(reservation, verifiedResult: verifiedResult, response: nil)
    }

    /// Seal verifies the exact pending ownership and outbox under the scope locks. Run the ordinary
    /// effect gate before returning retry data, including when a concurrent retry already sealed it.
    @discardableResult
    func seal<Value: Sendable>(
        _ reservation: RecoveryJournalReservation,
        verifiedResult: RecoveryJournalResult,
        response: (@Sendable (any Database) async throws -> Value)?
    ) async throws -> Value? {
        let operation = try boundOperation(reservation)
        try verifiedResult.validate(reservation: reservation)
        return try await transaction { connection, sql in
            guard try await load(operation.id, on: sql).reservation == reservation else { throw RecoveryGateError.mismatch }
            _ = try await gate(
                "seal", scopes: operation.scopes, on: sql, operation: operation, result: RecoveryJournalEncoding.encode(verifiedResult)
            )
            guard let response else {
                return nil
            }
            try await gate("effect", scopes: operation.scopes, on: sql)
            let value = try await response(connection)
            try await gate("finish_effect", scopes: operation.scopes, on: sql)
            return value
        }
    }

    func boundOperation(_ reservation: RecoveryJournalReservation) throws -> RecoveryGateOperation {
        guard reservation.binding == writer else { throw RecoveryGateError.mismatch }
        return try RecoveryGateOperation(reservation)
    }

    func transaction<Value: Sendable>(
        _ body: @escaping @Sendable (any Database, any SQLDatabase) async throws -> Value
    ) async throws -> Value {
        try await Self.transaction(on: database, body)
    }

    func browserEffect(_ scopes: RecoveryGateScopes, finalizing: Bool, on sql: any SQLDatabase) async throws {
        try await gate(finalizing ? "finish_effect" : "effect", scopes: scopes, on: sql)
    }

    @discardableResult
    private func gate(
        _ action: String,
        scopes: RecoveryGateScopes,
        on sql: any SQLDatabase,
        operation: RecoveryGateOperation? = nil,
        result: Data? = nil
    ) async throws -> String {
        let row = try await sql.raw("""
            SELECT public.trove_recovery_gate(
                \(bind: action), \(bind: writer.environmentID), \(bind: writer.datasetGeneration), \(bind: databaseEpoch),
                \(bind: scopes.json)::text::jsonb, \(bind: operation?.id), \(bind: operation?.requestBytes), \(bind: result)
            ) AS status
            """)
            .first()
        guard let row else { throw RecoveryGateError.invalid }
        let status = try row.decode(column: "status", as: String.self)
        switch status {
        case "ok", "retry", "sealed": return status
        case "inactive": throw RecoveryGateError.inactive
        case "pending": throw RecoveryGateError.pending
        case "missing": throw RecoveryGateError.missingTarget
        case "mismatch": throw RecoveryGateError.mismatch
        default: throw RecoveryGateError.invalid
        }
    }

    private func load(_ id: UUID, on sql: any SQLDatabase) async throws -> RecoveryGateRecord {
        let row = try await sql.raw("""
            SELECT request, scopes::text AS keys, candidate, reservation, winner, outbox, sealed, attempt_id, attempt_quiesced
            FROM public.recovery_operations o JOIN public.recovery_environment e USING (environment_id, generation, epoch)
            WHERE operation_id = \(bind: id) AND environment_id = \(bind: writer.environmentID)
                AND generation = \(bind: writer.datasetGeneration) AND epoch = \(bind: databaseEpoch) AND e.active
            """)
            .first()
        guard let row else { throw RecoveryGateError.inactive }
        return try decodeRecord(id, row: row, binding: writer)
    }

    private func decodeRecord(_ id: UUID, row: any SQLRow, binding: RecoveryJournalBinding) throws -> RecoveryGateRecord {
        let operation = try RecoveryGateOperation(
            id: id,
            request: RecoveryJournalEncoding.decode(RecoveryRestriction.self, from: row.decode(column: "request", as: Data.self)),
            scopes: RecoveryGateScopes(json: row.decode(column: "keys", as: String.self))
        )
        let sequence = try row.decode(column: "candidate", as: Int64?.self)
        let reservation = try sequence.map { number in
            guard let slot = UInt64(exactly: number), slot > 0 else { throw RecoveryGateError.mismatch }
            return try operation.reservation(binding: binding, sequence: slot)
        }
        let digest = try reservation.map { RecoveryJournalEncoding.digest(try RecoveryJournalEncoding.encode($0)) }
        guard digest == (try row.decode(column: "reservation", as: Data?.self)) else { throw RecoveryGateError.mismatch }
        let outbox = try row.decode(column: "outbox", as: Data?.self).map {
            try RecoveryJournalEncoding.decode(RecoveryJournalResult.self, from: $0)
        }
        if let outbox {
            guard let reservation else { throw RecoveryGateError.mismatch }
            try outbox.validate(reservation: reservation)
        }
        return try RecoveryGateRecord(
            operation: operation,
            reservation: reservation,
            winnerDigest: row.decode(column: "winner", as: Data?.self),
            outbox: outbox,
            sealed: row.decode(column: "sealed", as: Bool.self),
            attemptID: row.decode(column: "attempt_id", as: UUID?.self),
            attemptQuiesced: row.decode(column: "attempt_quiesced", as: Bool.self)
        )
    }
}


extension RecoveryGateRepository {
    /// A sealed retirement remains authoritative after a writer epoch replacement.
    func retiredArtifact(_ id: UUID, on sql: any SQLDatabase) async throws -> RecoveryGateRecord? {
        guard let row = try await sql.raw("""
            SELECT operation_id, o.epoch, request, scopes::text AS keys, candidate, reservation, winner, outbox, sealed, attempt_id, attempt_quiesced
            FROM public.recovery_operations o JOIN public.recovery_environment e USING (environment_id, generation)
            WHERE retired_artifact_id = \(bind: id) AND o.environment_id = \(bind: writer.environmentID)
                AND o.generation = \(bind: writer.datasetGeneration) AND e.active AND e.epoch = \(bind: databaseEpoch)
            """)
            .first() else {
                return nil
            }
        guard let epoch = UInt64(exactly: try row.decode(column: "epoch", as: Int64.self)), epoch > 0, epoch <= writer.writerEpoch else {
            throw RecoveryGateError.mismatch
        }
        let binding = RecoveryJournalBinding(environmentID: writer.environmentID, datasetGeneration: writer.datasetGeneration, writerEpoch: epoch)
        let record = try decodeRecord(row.decode(column: "operation_id", as: UUID.self), row: row, binding: binding)
        guard record.sealed, record.attemptID == nil, let result = record.outbox, record.winnerDigest == result.reservationDigest,
              case .artifactDiscard(let request) = record.operation.request, request.artifactID == id, case .artifactDiscarded = result.outcome else {
            throw RecoveryGateError.mismatch
        }
        return record
    }
}


extension RecoveryGateRepository {
    func sealedBrowserClose(_ session: RecoveryBrowserSession, on sql: any SQLDatabase) async throws -> RecoveryGateRecord? {
        let rows = try await sql.raw("""
            SELECT operation_id, epoch, request, scopes::text AS keys, candidate, reservation, winner, outbox, sealed, attempt_id, attempt_quiesced
            FROM public.recovery_operations WHERE environment_id = \(bind: writer.environmentID) AND generation = \(bind: writer.datasetGeneration)
                AND \(try session.decisionFilter()) LIMIT 2
            """)
            .all()
        guard let row = rows.first else {
            return nil
        }
        guard rows.count == 1, let epoch = UInt64(exactly: try row.decode(column: "epoch", as: Int64.self)),
              epoch > 0, epoch <= writer.writerEpoch else { throw RecoveryGateError.mismatch }
        let binding = RecoveryJournalBinding(environmentID: writer.environmentID, datasetGeneration: writer.datasetGeneration, writerEpoch: epoch)
        let record = try decodeRecord(row.decode(column: "operation_id", as: UUID.self), row: row, binding: binding)
        guard record.sealed, record.attemptID == nil, let outbox = record.outbox, record.winnerDigest == outbox.reservationDigest,
              case .browserClosed = outbox.outcome else { throw RecoveryGateError.mismatch }
        return record
    }
}


extension RecoveryGateRepository {
    /// Keep the ordered write locks and pending checks during discovery. Discard callback writes.
    /// Registration repeats the plan under its full closure. Only a drained claim can mutate it.
    func planRestriction<Value: Sendable>(
        _ scopes: RecoveryGateScopes,
        perform: @escaping @Sendable (any Database) async throws -> Value
    ) async throws -> Value {
        guard !scopes.write.isEmpty else { throw RecoveryGateError.invalid }
        return try await transaction { connection, sql in
            try await gate("plan", scopes: scopes, on: sql)
            try await sql.raw("SAVEPOINT restriction_plan").run()
            let value = try await perform(connection)
            try await gate("finish_plan", scopes: scopes, on: sql)
            try await sql.raw("ROLLBACK TO SAVEPOINT restriction_plan").run()
            try await sql.raw("RELEASE SAVEPOINT restriction_plan").run()
            return value
        }
    }
}
