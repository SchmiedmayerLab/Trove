// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit


extension RecoveryArtifactDiscard {
    typealias Authorize = @Sendable (any Database) async throws -> Void

    // The marker and native state/audit change commit with the outbox. The caller can claim physical cleanup only after sealing.
    // swiftlint:disable:next function_parameter_count
    static func schedule(
        _ reference: ArtifactReference,
        declarationID: UUID?,
        now: Date,
        context: AuditEvent.Context,
        runtime: RecoveryMembershipRuntime,
        authorize: @escaping Authorize
    ) async throws {
        let gates = runtime.gates
        let proposed = try await capture(reference, declarationID: declarationID, on: gates.database)
        let scopes = try RecoveryGateScopes(journal: proposed.scopes)
        let record: RecoveryGateRecord
        var reconcileAbandon = false
        if let pending = try await gates.pendingArtifact(reference.id) {
            guard case .artifactDiscard(let existing) = pending.operation.request, try existing.matches(reference) else {
                throw RecoveryGateError.mismatch
            }
            // The expired-attempt cleanup authority can reconcile an undecided abandon under its original reservation.
            // The decision rechecks the exact lease, owner, attempt and stricter abandon receipt guard.
            reconcileAbandon = declarationID == nil && existing.declarationID != nil && pending.outbox == nil
            guard existing == proposed || reconcileAbandon || (declarationID == nil && pending.outbox != nil) else {
                throw RecoveryGateError.pending
            }
            try await gates.transaction { transaction, _ in try await authorize(transaction) }
            record = pending
        } else {
            let required = try await gates.effect(scopes) { transaction in
                try await authorize(transaction)
                return try await proposed.eligible(at: now, runtime: runtime, on: transaction)
            }
            guard required else {
                return
            }
            record = try await gates.register(.init(id: UUID(), request: .artifactDiscard(proposed), scopes: scopes)) { transaction in
                try await authorize(transaction)
                guard try await proposed.eligible(at: now, runtime: runtime, on: transaction) else { throw RecoveryGateError.mismatch }
            }
        }
        try await finish(record, now: now, context: context, runtime: runtime, authorize: authorize, reconcileAbandon: reconcileAbandon)
    }

    // swiftlint:disable:next function_parameter_count
    private static func finish(
        _ record: RecoveryGateRecord,
        now: Date,
        context: AuditEvent.Context,
        runtime: RecoveryMembershipRuntime,
        authorize: @escaping Authorize,
        reconcileAbandon: Bool
    ) async throws {
        guard case .artifactDiscard(let request) = record.operation.request else { throw RecoveryGateError.mismatch }
        let reservation: RecoveryJournalReservation
        let result: RecoveryJournalResult
        if let outbox = record.outbox, let existing = record.reservation {
            reservation = existing
            result = outbox
        } else {
            reservation = try await runtime.reserve(record)
            result = try await runtime.gates.decide(reservation) { transaction in
                try await authorize(transaction)
                if reconcileAbandon { try await request.requireExpiredAbandon(at: now, on: transaction) }
                guard try await request.eligible(at: now, runtime: runtime, on: transaction) else {
                    return .rejected
                }
                return .artifactDiscarded(try await request.discard(reservation: reservation, now: now, context: context, on: transaction))
            }
        }
        try await runtime.seal(result, reservation: reservation)
    }

    private func requireExpiredAbandon(at now: Date, on transaction: any Database) async throws {
        guard let sql = transaction as? any SQLDatabase, let row = try await lockedArtifact(on: transaction),
              let declarationID, row.expiresAt <= now else { throw RecoveryGateError.pending }
        try await requireAttempt(on: sql)
        guard try await sql.raw("""
            SELECT 1 FROM public.recording_transfer_attempts WHERE artifact_id = \(bind: artifactID)
                AND transfer_row_id = \(bind: declarationID) AND lease_expires_at <= \(bind: now)
            """)
            .all().count == 1 else { throw RecoveryGateError.pending }
    }

    private func eligible(at now: Date, runtime: RecoveryMembershipRuntime, on transaction: any Database) async throws -> Bool {
        guard let sql = transaction as? any SQLDatabase, let row = try await lockedArtifact(on: transaction) else {
            throw RecoveryGateError.missingTarget
        }
        if row.state == .discarding {
            try await requireAttempt(on: sql)
            try await requireSealed(row, runtime: runtime, on: sql)
            return false
        }
        guard row.state == .staging || row.state == .ready else {
            return false
        }
        guard row.lastDeletedAt == nil else { throw RecoveryGateError.mismatch }
        if declarationID == nil, row.cleanupAfter.map({ $0 <= now }) != true {
            return false
        }
        try await requireAttempt(on: sql)
        do {
            try await requireUnreferenced(at: "\(bind: now)", on: sql)
        } catch RecoveryGateError.mismatch {
            return false
        }
        return true
    }

    private func discard(
        reservation: RecoveryJournalReservation, now: Date, context: AuditEvent.Context, on transaction: any Database
    ) async throws -> RecoveryArtifactDiscardEffect {
        guard let sql = transaction as? any SQLDatabase else { throw RecoveryGateError.unsupportedDatabase }
        guard let row = try await lockedArtifact(on: transaction), row.state == .staging || row.state == .ready else {
            throw RecoveryGateError.mismatch
        }
        guard try await sql.raw("""
            UPDATE public.recovery_operations SET retired_artifact_id = \(bind: artifactID)
            WHERE operation_id = \(bind: reservation.operationID) AND request = \(bind: RecoveryJournalEncoding.encode(reservation.operation))
                AND retired_artifact_id IS NULL AND NOT sealed AND outbox IS NULL RETURNING operation_id
            """)
            .all().count == 1 else { throw RecoveryGateError.mismatch }
        guard let time = try await sql.raw("""
            UPDATE public.stored_artifacts SET state = 'discarding', cleanup_after = \(bind: now)
            WHERE id = \(bind: artifactID) AND state = \(bind: row.state.rawValue) AND \(Self.noReferences(qualified: true))
            RETURNING (extract(epoch FROM cleanup_after) * 1000000)::bigint AS micros
            """)
            .first(decodingColumn: "micros", as: Int64.self) else { throw RecoveryGateError.mismatch }
        let scope = try artifactScope
        let audit = try await AuditRepository.recordMutation(.init(
            context: context, action: scope.discardAction, scope: scope.auditScope, target: .init(id: artifactID)
        ), on: transaction)
        return .init(predecessor: row.state, effectiveAtMicroseconds: time, auditID: audit.id)
    }

    @discardableResult
    func requireSealed(_ row: StoredArtifact, runtime: RecoveryMembershipRuntime, on sql: any SQLDatabase) async throws -> RecoveryGateRecord {
        guard row.state == .discarding, let record = try await runtime.gates.retiredArtifact(artifactID, on: sql),
              case .artifactDiscard(let request) = record.operation.request, try request.matches(row.reference()),
              request.enrollmentParticipantID == enrollmentParticipantID,
              let result = record.outbox, case .artifactDiscarded(let effect) = result.outcome else { throw RecoveryGateError.mismatch }
        try await request.requireUnreferenced(at: effect.timestamp, on: sql)
        try await request.requireAttempt(on: sql)
        try await request.verifyAudit(effect, on: sql)
        return record
    }
}
