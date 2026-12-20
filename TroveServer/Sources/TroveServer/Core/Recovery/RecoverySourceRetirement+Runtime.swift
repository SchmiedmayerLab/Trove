// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT

import Fluent
import Foundation


extension RecoverySourceRetirement {
    private enum Preparation: Sendable {
        case complete(State)
        case restrict(RecoverySourceRetirement)
    }

    static func revoke(
        _ target: Target, context: AuthContext, recovery: RecoveryMembershipMode, on database: any Database
    ) async throws -> (State, Bool) {
        if case .active(let runtime) = recovery {
            return try await journal(target, context: context, runtime: runtime)
        }
        return try await database.transaction { transaction in
            try await TeamRows.useReadCommitted(on: transaction)
            guard try await RecoveryWithdrawal.inactive(on: sql(transaction)) else { throw RecoveryGateError.inactive }
            let state = try await lock(target, context: context, on: transaction)
            let request = try await capture(state, principal: nil, on: transaction)
            if state.revoked {
                let effective = try await time(state, revoked: true, on: transaction)
                try await request.verifyAudit(effective: effective, actor: context.auditContext.actor, on: transaction)
                return (state, false)
            }
            _ = try await request.apply(state, context: context.auditContext, on: transaction)
            return (try await load(target, participant: state.source.participantID, on: transaction), true)
        }
    }

    private static func journal(
        _ target: Target, context: AuthContext, runtime: RecoveryMembershipRuntime
    ) async throws -> (State, Bool) {
        let gates = runtime.gates
        guard let owner = try await ProfileRepository(database: gates.database)
            .findByIdentity(issuer: context.issuer, subject: context.subject) else {
            throw ServerError.notFound("Participant profile not found")
        }
        let initial = try await load(target, participant: owner.requireID(), on: gates.database)
        let scopes = try RecoveryGateScopes(write: [initial.scope])
        let record: RecoveryGateRecord
        if let pending = try await gates.pendingSourceRetirement(initial.scope) {
            guard case .sourceRetirement(let existing) = pending.operation.request, existing.scope == initial.scope else {
                throw RecoveryGateError.pending
            }
            try await gates.transaction { transaction, _ in
                _ = try await verify(existing, target: target, context: context, runtime: runtime, on: transaction)
            }
            record = pending
        } else {
            let prepare: @Sendable (any Database) async throws -> Preparation = { transaction in
                let state = try await lock(target, context: context, on: transaction)
                guard state.scope == initial.scope else { throw RecoveryGateError.mismatch }
                let principal = try await runtime.principal(context.auditContext.actor, transaction)
                let request = try await capture(state, principal: principal, on: transaction)
                try await request.verifyNativeCreation(actor: context.auditContext.actor, on: transaction)
                if state.revoked {
                    let effective = try await time(state, revoked: true, on: transaction)
                    try await request.verifyAudit(effective: effective, actor: context.auditContext.actor, on: transaction)
                    return .complete(state)
                }
                return .restrict(request)
            }
            switch try await gates.effect(scopes, perform: prepare) {
            case .complete(let state):
                return (state, false)
            case .restrict(let request):
                let operation = try RecoveryGateOperation(id: UUID(), request: .sourceRetirement(request), scopes: scopes)
                record = try await gates.register(operation) { transaction in
                    guard case .restrict(let current) = try await prepare(transaction), current == request else { throw RecoveryGateError.mismatch }
                }
            }
        }
        return try await finish(record, target: target, context: context, runtime: runtime)
    }

    private static func verify(
        _ request: Self, target: Target, context: AuthContext, runtime: RecoveryMembershipRuntime, on transaction: any Database
    ) async throws -> State {
        let state = try await lock(target, context: context, on: transaction)
        let principal = try await runtime.principal(context.auditContext.actor, transaction)
        guard try await capture(state, principal: principal, on: transaction) == request else { throw RecoveryGateError.mismatch }
        try await request.verifyNativeCreation(actor: context.auditContext.actor, on: transaction)
        return state
    }

    private static func finish(
        _ record: RecoveryGateRecord, target: Target, context: AuthContext, runtime: RecoveryMembershipRuntime
    ) async throws -> (State, Bool) {
        guard case .sourceRetirement(let request) = record.operation.request else { throw RecoveryGateError.mismatch }
        let reservation: RecoveryJournalReservation
        let result: RecoveryJournalResult
        if let outbox = record.outbox, let existing = record.reservation {
            reservation = existing
            result = outbox
        } else {
            reservation = try await runtime.reserve(record)
            result = try await runtime.gates.decide(reservation) { transaction in
                let state = try await verify(request, target: target, context: context, runtime: runtime, on: transaction)
                return .sourceRetired(try await request.apply(state, context: context.auditContext, on: transaction))
            }
        }
        guard case .sourceRetired(let effect) = result.outcome else {
            try await runtime.seal(result, reservation: reservation)
            throw ServerError.conflict("Source revocation could not be applied")
        }
        let sealed = try await runtime.seal(result, reservation: reservation) { transaction in
            let state = try await verify(request, target: target, context: context, runtime: runtime, on: transaction)
            guard state.revoked, try await time(state, revoked: true, on: transaction) == effect.effectiveAtMicroseconds else {
                throw RecoveryGateError.mismatch
            }
            try await request.verifyAudit(
                effective: effect.effectiveAtMicroseconds, actor: context.auditContext.actor, on: transaction, auditID: effect.auditID
            )
            return state
        }
        guard let sealed else { throw RecoveryGateError.mismatch }
        // A retried unsealed commit still owes the post-seal participant refresh.
        return (sealed, true)
    }
}
