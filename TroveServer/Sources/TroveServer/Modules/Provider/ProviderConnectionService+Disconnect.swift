// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit


extension ProviderConnectionService {
    private enum DisconnectPreparation: Sendable {
        case complete(Status)
        case restrict(RecoveryProviderLink)
    }

    static func journalDisconnect(id: UUID, actor: AuthContext, runtime: RecoveryMembershipRuntime) async throws -> Status {
        let gates = runtime.gates
        let (scope, generation) = try await RecoveryProviderLink.identify(id, actor: actor.auditContext.actor, on: gates.database)
        let scopes = try RecoveryGateScopes(write: [scope])
        let record: RecoveryGateRecord
        if let pending = try await gates.pendingProviderDisconnect(id) {
            guard case .providerDisconnect(let link) = pending.operation.request, link.scope == scope,
                  generation == link.generation || generation == link.generation + 1 else { throw RecoveryGateError.pending }
            try await gates.transaction { transaction, _ in
                _ = try await Self.verifyDisconnect(link, result: pending.outbox, actor: actor, runtime: runtime, on: transaction)
            }
            record = pending
        } else {
            let preparation = try await gates.effect(scopes) { transaction -> DisconnectPreparation in
                let current = try await RecoveryProviderLink.lock(
                    scope, actor: actor.auditContext.actor, principal: runtime.principal, on: transaction
                )
                let connection = current.connection
                guard connection.generation == generation else { throw RecoveryGateError.mismatch }
                if connection.status == .disconnected {
                    try await RecoveryProviderLink.requireDisconnected(connection, on: transaction)
                    _ = try await current.capture(on: transaction, generation: generation - 1)
                    _ = try await RecoveryProviderLink.disconnectAudit(connection, owner: current.owner, on: transaction)
                    return .complete(try await Self.status(connection, on: transaction))
                }
                return .restrict(try await current.capture(on: transaction))
            }
            switch preparation {
            case .complete(let status):
                return status
            case .restrict(let link):
                let operation = try RecoveryGateOperation(id: UUID(), request: .providerDisconnect(link), scopes: scopes)
                record = try await gates.register(operation) { transaction in
                    _ = try await Self.verifyDisconnect(link, result: nil, actor: actor, runtime: runtime, on: transaction)
                }
            }
        }
        return try await Self.finishDisconnect(record, actor: actor, runtime: runtime)
    }

    private static func verifyDisconnect(
        _ link: RecoveryProviderLink,
        result: RecoveryJournalResult?,
        actor: AuthContext,
        runtime: RecoveryMembershipRuntime,
        on transaction: any Database
    ) async throws -> ProviderConnection {
        let current = try await RecoveryProviderLink.lock(
            link.scope, actor: actor.auditContext.actor, principal: runtime.principal, on: transaction
        )
        let connection = current.connection
        guard try await current.capture(on: transaction, generation: link.generation) == link else { throw RecoveryGateError.mismatch }
        if let result {
            try await RecoveryProviderLink.requireDisconnected(connection, on: transaction)
            guard case .providerDisconnected(let effect) = result.outcome,
                  try await RecoveryProviderLink.disconnectAudit(connection, owner: current.owner, on: transaction) == effect else {
                throw RecoveryGateError.mismatch
            }
        } else {
            guard connection.generation == link.generation, connection.status != .disconnected else { throw RecoveryGateError.mismatch }
        }
        return connection
    }

    private static func finishDisconnect(
        _ record: RecoveryGateRecord, actor: AuthContext, runtime: RecoveryMembershipRuntime
    ) async throws -> Status {
        guard case .providerDisconnect(let link) = record.operation.request else { throw RecoveryGateError.mismatch }
        let reservation: RecoveryJournalReservation
        let result: RecoveryJournalResult
        if let outbox = record.outbox, let existing = record.reservation {
            reservation = existing
            result = outbox
        } else {
            reservation = try await runtime.reserve(record)
            result = try await runtime.gates.decide(reservation) { transaction in
                let current = try await verifyDisconnect(link, result: nil, actor: actor, runtime: runtime, on: transaction)
                let receipt = try await applyDisconnect(current, context: actor.auditContext, on: transaction)
                let disconnected = try await ProviderSQL.connection(link.connectionID, on: transaction)
                try await RecoveryProviderLink.requireDisconnected(disconnected, on: transaction)
                let effect = try await RecoveryProviderLink.disconnectAudit(disconnected, owner: actor.auditContext.actor, on: transaction)
                guard effect.auditID == receipt.id else { throw RecoveryGateError.mismatch }
                return .providerDisconnected(effect)
            }
        }
        let response = try await runtime.seal(result, reservation: reservation) { transaction in
            let connection = try await verifyDisconnect(link, result: result, actor: actor, runtime: runtime, on: transaction)
            return try await status(connection, on: transaction)
        }
        guard let response else { throw RecoveryGateError.mismatch }
        return response
    }

    /// Registration of a disconnect holds this same participant lock until its pending row commits.
    /// Read pending state in a fresh statement after acquiring the lock, including after the external exchange.
    func requireLinkAvailable(participant: UUID, registration: UUID, on transaction: any Database) async throws {
        guard transaction.inTransaction else { throw AuditError.transactionRequired }
        let sql = try ProviderSQL.sql(transaction)
        guard case .active(let runtime) = recovery else {
            guard try await RecoveryWithdrawal.inactive(on: sql) else { throw RecoveryGateError.inactive }
            return
        }
        let gates = runtime.gates
        guard sql.dialect.name == "postgresql", try await sql.raw("""
            SELECT singleton FROM public.recovery_environment WHERE active AND environment_id = \(bind: gates.writer.environmentID)
                AND generation = \(bind: gates.writer.datasetGeneration) AND epoch = \(bind: try gates.databaseEpoch)
                AND current_setting('transaction_isolation') = 'read committed' FOR SHARE NOWAIT
            """)
            .all().count == 1 else { throw RecoveryGateError.inactive }
        guard try await sql.raw("""
            SELECT 1 FROM public.recovery_pending p JOIN public.recovery_scopes s USING (scope_kind, scope_id, scope_namespace)
            WHERE p.writing AND (
                (s.scope_kind = 8 AND s.participant_id = \(bind: participant) AND s.provider_registration_id = \(bind: registration))
                OR (s.scope_kind = 7 AND s.scope_id = \(bind: registration))
                OR (s.scope_kind = 3 AND s.scope_id = \(bind: participant))
            ) LIMIT 1
            """)
            .all().isEmpty else { throw ProviderFailure.fenced }
    }
}
