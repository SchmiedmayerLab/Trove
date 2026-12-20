// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit


extension RecoveryBrowserClose {
    static func close(_ actor: AuthContext, runtime: RecoveryMembershipRuntime) async throws {
        let session = try Downloads.Session(actor).binding
        let scopes = try RecoveryGateScopes(journal: session.scopes)
        let gates = runtime.gates
        let record: RecoveryGateRecord
        if let pending = try await gates.pendingBrowserClose(session) {
            try await gates.transaction { transaction, _ in
                try await verify(pending, actor: actor, runtime: runtime, on: transaction)
            }
            record = pending
        } else {
            let plan = try await gates.planRestriction(scopes) { transaction -> (Self?, RecoveryGateRecord?) in
                if let sealed = try await gates.sealedBrowserClose(session, on: sql(transaction)) {
                    try await verify(sealed, actor: actor, runtime: runtime, on: transaction)
                    return (nil, sealed)
                }
                return try await (capture(actor, runtime: runtime, on: transaction), nil)
            }
            if let sealed = plan.1 {
                // Exact readback also verifies the independently supplied sequence-to-epoch mapping.
                guard let reservation = sealed.reservation, let result = sealed.outbox,
                      try await runtime.journal.readResult(for: reservation) == result else { throw RecoveryGateError.mismatch }
                try await gates.effect(scopes) { transaction in
                    guard try await gates.sealedBrowserClose(session, on: sql(transaction)) == sealed else {
                        throw RecoveryGateError.mismatch
                    }
                    try await verify(sealed, actor: actor, runtime: runtime, on: transaction)
                }
                return
            }
            guard let request = plan.0 else { throw RecoveryGateError.mismatch }
            let operation = try RecoveryGateOperation(id: UUID(), request: .browserClose(request), scopes: scopes)
            record = try await gates.register(operation) { transaction in
                guard try await capture(actor, runtime: runtime, on: transaction) == request else { throw RecoveryGateError.mismatch }
            }
        }
        try await finish(record, actor: actor, runtime: runtime)
    }

    private static func capture(_ actor: AuthContext, runtime: RecoveryMembershipRuntime, on transaction: any Database) async throws -> Self {
        let session = try Downloads.Session(actor).binding
        let sql = try sql(transaction)
        try await session.requireOpen(on: sql)
        guard try await !session.hasDecision(on: sql) else { throw RecoveryGateError.mismatch }
        let principal = try await runtime.principal(actor.auditContext.actor, transaction)
        let current = try await rows(session, principalID: principal, closing: runtime.gates.writer, on: sql)
        guard current.allSatisfy({ $0.session.actor == actor.auditContext.actor && $0.state == $0.transfer.predecessor }) else {
            throw RecoveryGateError.mismatch
        }
        return Self(browserSession: session, principalID: principal, transfers: current.map(\.transfer).filter { $0.predecessor.cancellable })
    }

    private static func verify(
        _ record: RecoveryGateRecord, actor: AuthContext, runtime: RecoveryMembershipRuntime, on transaction: any Database
    ) async throws {
        guard case .browserClose(let request) = record.operation.request,
              try Downloads.Session(actor).binding == request.browserSession,
              try await runtime.principal(actor.auditContext.actor, transaction) == request.principalID else { throw RecoveryGateError.mismatch }
        if let result = record.outbox {
            try await request.verifyClosed(
                result,
                principal: runtime.principal,
                session: Downloads.Session(actor),
                origin: record.sealed ? .checkpoint : .live,
                on: transaction
            )
        } else {
            guard try await capture(actor, runtime: runtime, on: transaction) == request else { throw RecoveryGateError.mismatch }
        }
    }

    private static func finish(_ record: RecoveryGateRecord, actor: AuthContext, runtime: RecoveryMembershipRuntime) async throws {
        guard case .browserClose(let request) = record.operation.request else { throw RecoveryGateError.mismatch }
        let reservation: RecoveryJournalReservation
        let result: RecoveryJournalResult
        if let outbox = record.outbox, let existing = record.reservation {
            reservation = existing
            result = outbox
        } else {
            if let winner = record.winnerDigest {
                guard let slot = record.reservation?.sequence, let stored = try await runtime.journal.readReservation(at: slot) else {
                    throw RecoveryJournalError.missingReservation
                }
                guard try RecoveryJournalEncoding.digest(RecoveryJournalEncoding.encode(stored)) == winner else {
                    throw RecoveryJournalError.conflictingBytes
                }
            }
            // This snapshot cannot clear a quiesced attempt. Always reacquire the shared reservation gate.
            reservation = try await runtime.reserve(record)
            guard try await runtime.journal.readResult(for: reservation) == nil else { throw RecoveryJournalError.conflictingBytes }
            result = try await runtime.gates.decide(reservation) { transaction in
                try await verify(record, actor: actor, runtime: runtime, on: transaction)
                try await Downloads.cancelSession(request.browserSession, on: sql(transaction))
                let effect = try await request.audit(context: actor.auditContext, on: transaction)
                try await request.verifyClosed(
                    RecoveryJournalResult(reservation: reservation, outcome: .browserClosed(effect)),
                    principal: runtime.principal,
                    session: Downloads.Session(actor),
                    origin: .live,
                    on: transaction
                )
                return .browserClosed(effect)
            }
        }
        guard case .browserClosed = result.outcome else { throw RecoveryGateError.mismatch }
        let verified = try await runtime.seal(result, reservation: reservation) { transaction in
            guard try await runtime.principal(actor.auditContext.actor, transaction) == request.principalID else {
                throw RecoveryGateError.mismatch
            }
            try await request.verifyClosed(result, principal: runtime.principal, session: Downloads.Session(actor), origin: .live, on: transaction)
            return true
        }
        guard verified == true else { throw RecoveryGateError.mismatch }
    }
}
