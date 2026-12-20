// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation


extension ParticipantEnrollmentService {
    func journalWithdrawal(
        _ owner: Enrollment, context: AuditEvent.Context, runtime: RecoveryMembershipRuntime
    ) async throws -> Enrollment {
        let gates = runtime.gates
        let id = try owner.requireID()
        let record: RecoveryGateRecord
        if let pending = try await gates.pendingWithdrawal(id), !pending.sealed {
            guard case .withdrawal(let request) = pending.operation.request,
                  request.enrollmentID == id, request.participantID == owner.$participant.id,
                  request.studyID == owner.$study.id else { throw RecoveryGateError.pending }
            try await gates.transaction { transaction, _ in
                guard try await runtime.principal(context.actor, transaction) == request.principalID else {
                    throw RecoveryGateError.mismatch
                }
            }
            record = pending
        } else {
            record = try await registerWithdrawal(owner, context: context, runtime: runtime)
        }
        guard case .withdrawal(let request) = record.operation.request else { throw RecoveryGateError.mismatch }
        let reservation: RecoveryJournalReservation
        let result: RecoveryJournalResult
        if let committed = record.outbox, let existing = record.reservation {
            reservation = existing
            result = committed
        } else {
            reservation = try await runtime.reserve(record)
            do {
                result = try await decideWithdrawal(request, reservation: reservation, context: context, runtime: runtime)
            } catch RecoveryGateError.missingTarget {
                let rejected = try RecoveryJournalResult(reservation: reservation, outcome: .rejected)
                try await gates.rejectMissing(reservation, result: rejected)
                result = rejected
            }
        }
        guard case .withdrawn(let effect) = result.outcome else {
            try await runtime.seal(result, reservation: reservation)
            throw RecoveryGateError.mismatch
        }
        return try await sealWithdrawal(result, effect: effect, reservation: reservation, context: context, runtime: runtime)
    }

    private func sealWithdrawal(
        _ result: RecoveryJournalResult,
        effect: RecoveryWithdrawalEffect,
        reservation: RecoveryJournalReservation,
        context: AuditEvent.Context,
        runtime: RecoveryMembershipRuntime
    ) async throws -> Enrollment {
        guard case .withdrawal(let request) = reservation.operation else { throw RecoveryGateError.mismatch }
        let id = request.enrollmentID
        let response: Enrollment? = try await runtime.seal(result, reservation: reservation) { transaction in
            let (enrollment, _) = try await RecoveryWithdrawal.lock(
                participantID: request.participantID, enrollmentID: id, actor: context.actor, on: transaction
            )
            let principal = try await runtime.principal(context.actor, transaction)
            let actual = try await RecoveryWithdrawal.capture(enrollment, principalID: principal, at: Date(), on: transaction)
            try request.verifyOwner(actual)
            guard actual.adoptions == request.adoptions, actual.revision == request.revision,
                  enrollment.stateVersion == effect.resultingVersion, enrollment.taskClosureBase == effect.taskClosureBase,
                  try await RecoveryWithdrawal.effectiveTime(id, on: transaction) == effect.effectiveAtMicroseconds else {
                throw RecoveryGateError.mismatch
            }
            return enrollment
        }
        guard let response else { throw RecoveryGateError.mismatch }
        return response
    }

    private func decideWithdrawal(
        _ request: RecoveryWithdrawal, reservation: RecoveryJournalReservation, context: AuditEvent.Context, runtime: RecoveryMembershipRuntime
    ) async throws -> RecoveryJournalResult {
        let id = request.enrollmentID
        return try await runtime.gates.decide(reservation) { transaction in
            let (enrollment, _) = try await RecoveryWithdrawal.lock(
                participantID: request.participantID, enrollmentID: id, actor: context.actor, on: transaction
            )
            let principal = try await runtime.principal(context.actor, transaction)
            guard enrollment.withdrawnAt == nil,
                  try await RecoveryWithdrawal.capture(enrollment, principalID: principal, at: Date(), on: transaction) == request else {
                return .rejected
            }
            let receipt = try await self.applyWithdrawal(enrollment, context: context, on: transaction)
            guard let stored = try await Enrollment.find(id, on: transaction), let base = stored.taskClosureBase else {
                throw RecoveryGateError.mismatch
            }
            return .withdrawn(.init(
                resultingVersion: stored.stateVersion,
                effectiveAtMicroseconds: try await RecoveryWithdrawal.effectiveTime(id, on: transaction),
                auditID: receipt.id,
                taskClosureBase: base
            ))
        }
    }

    private func registerWithdrawal(
        _ owner: Enrollment, context: AuditEvent.Context, runtime: RecoveryMembershipRuntime
    ) async throws -> RecoveryGateRecord {
        let gates = runtime.gates
        let id = try owner.requireID()
        guard let study = try await Study.find(owner.$study.id, on: gates.database) else { throw RecoveryGateError.missingTarget }
        let scopes = try RecoveryGateScopes(write: [
            .enrollment(team: study.$group.id, study: owner.$study.id, participant: owner.$participant.id, enrollment: id)
        ])
        let plan: @Sendable (any Database) async throws -> RecoveryWithdrawal = { transaction in
            let (enrollment, _) = try await RecoveryWithdrawal.lock(
                participantID: owner.$participant.id, enrollmentID: id, actor: context.actor, on: transaction
            )
            guard enrollment.withdrawnAt == nil else { throw ServerError.conflict("Already withdrawn from this study") }
            let principal = try await runtime.principal(context.actor, transaction)
            return try await RecoveryWithdrawal.capture(enrollment, principalID: principal, at: Date(), on: transaction)
        }
        let request = try await gates.planRestriction(scopes, perform: plan)
        let operation = try RecoveryGateOperation(id: UUID(), request: .withdrawal(request), scopes: scopes)
        return try await gates.register(operation) { transaction in
            guard try await plan(transaction) == request else { throw RecoveryGateError.mismatch }
        }
    }
}
