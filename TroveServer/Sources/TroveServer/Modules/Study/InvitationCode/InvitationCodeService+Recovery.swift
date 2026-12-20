// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation


extension InvitationCodeService {
    private enum JournalPreparation: Sendable {
        case completed(Enrollment?)
        case registered(RecoveryGateRecord)
    }

    func retire(_ command: CodeCommand) async throws -> Enrollment? {
        do {
            if case .active(let runtime) = recovery {
                switch try await prepareRestriction(command, runtime: runtime) {
                case .completed(let enrollment): return enrollment
                case .registered(let record): return try await finishRestriction(command, record: record, runtime: runtime)
                }
            }
            return try await studyEffect(command.study, writing: true) { transaction in
                try await self.authorize(command, on: transaction)
                switch try await self.prepareCode(command, principal: nil, enrollmentID: nil, on: transaction) {
                case .retired(let enrollment): return enrollment
                case .retire(let request): return try await self.applyCode(request, context: command.context, on: transaction).1
                }
            }
        } catch is RecoveryGateError {
            throw GroupService.recoveryUnavailable
        } catch is RecoveryJournalError {
            throw GroupService.recoveryUnavailable
        }
    }

    private func verifyRequest(
        _ command: CodeCommand, request: RecoveryInvitationCode, runtime: RecoveryMembershipRuntime, on transaction: any Database
    ) async throws {
        try await authorize(command, on: transaction)
        _ = try await lockCode(command, on: transaction)
        guard try command.matches(request), try await runtime.principal(command.context.actor, transaction) == request.principalID,
              try await RecoveryInvitationCode.codeCreation(request.codeID, on: transaction) == request.createdAtMicroseconds else {
            throw RecoveryGateError.mismatch
        }
    }

    private func prepareRestriction(
        _ command: CodeCommand, runtime: RecoveryMembershipRuntime
    ) async throws -> JournalPreparation {
        let gates = runtime.gates
        let study = try command.study.requireID()
        if let pending = try await gates.pendingStudy(study), !pending.sealed {
            guard case .invitationCode(let request) = pending.operation.request, try command.matches(request) else {
                throw RecoveryGateError.pending
            }
            try await gates.transaction { transaction, _ in
                try await self.verifyRequest(command, request: request, runtime: runtime, on: transaction)
            }
            return .registered(pending)
        }
        let scopes = try RecoveryGateScopes(write: [.study(team: command.study.$group.id, study: study)])
        let plan: @Sendable (any Database) async throws -> CodePreparation = { transaction in
            try await self.authorize(command, on: transaction)
            let principal = try await runtime.principal(command.context.actor, transaction)
            return try await self.prepareCode(command, principal: principal, enrollmentID: nil, on: transaction)
        }
        switch try await gates.planRestriction(scopes, perform: plan) {
        case .retired(let enrollment): return .completed(enrollment)
        case .retire(let request):
            let operation = try RecoveryGateOperation(id: UUID(), request: .invitationCode(request), scopes: scopes)
            let record = try await gates.register(operation) { transaction in
                guard case .retire(let current) = try await plan(transaction), current == request else { throw RecoveryGateError.mismatch }
            }
            return .registered(record)
        }
    }

    private func finishRestriction(
        _ command: CodeCommand, record: RecoveryGateRecord, runtime: RecoveryMembershipRuntime
    ) async throws -> Enrollment? {
        guard case .invitationCode(let request) = record.operation.request else { throw RecoveryGateError.mismatch }
        let reservation: RecoveryJournalReservation
        let result: RecoveryJournalResult
        if let committed = record.outbox, let existing = record.reservation {
            reservation = existing
            result = committed
        } else {
            reservation = try await runtime.reserve(record)
            do {
                result = try await decideCode(command, request: request, reservation: reservation, runtime: runtime)
            } catch RecoveryGateError.missingTarget {
                let rejected = try RecoveryJournalResult(reservation: reservation, outcome: .rejected)
                try await runtime.gates.rejectMissing(reservation, result: rejected)
                result = rejected
            }
        }
        guard case .invitationCodeRetired(let effect) = result.outcome else {
            try await runtime.seal(result, reservation: reservation)
            throw ServerError.conflict("Invitation code admission changed")
        }
        let response: Enrollment?? = try await runtime.seal(result, reservation: reservation) { transaction in
            try await self.verifyRequest(command, request: request, runtime: runtime, on: transaction)
            return try await self.response(command, request: request, effect: effect, on: transaction)
        }
        guard let response else { throw RecoveryGateError.mismatch }
        return response
    }

    private func decideCode(
        _ command: CodeCommand, request: RecoveryInvitationCode, reservation: RecoveryJournalReservation, runtime: RecoveryMembershipRuntime
    ) async throws -> RecoveryJournalResult {
        try await runtime.gates.decide(reservation) { transaction in
            do {
                try await self.verifyRequest(command, request: request, runtime: runtime, on: transaction)
                guard case .retire(let current) = try await self.prepareCode(
                    command, principal: request.principalID, enrollmentID: request.redemption?.enrollmentID, on: transaction
                ), current == request else { return .rejected }
                return .invitationCodeRetired(try await self.applyCode(request, context: command.context, on: transaction).0)
            } catch is ServerError {
                return .rejected
            } catch where (error as? any DatabaseError)?.isConstraintFailure == true {
                return .rejected
            }
        }
    }
}
