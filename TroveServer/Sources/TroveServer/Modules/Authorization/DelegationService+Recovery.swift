// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation


extension DelegationService {
    private enum RevocationPreparation: Sendable {
        case complete(DelegationGrant)
        case restrict(RecoveryDelegationRevocation)
    }

    private enum JournalPreparation: Sendable {
        case complete(DelegationGrant)
        case registered(RecoveryGateRecord)
    }

    private static func lockStudy(_ studyID: UUID, team: UUID, on transaction: any Database) async throws -> Study {
        guard try await TeamRows.lock(team, on: transaction) != nil else { throw RecoveryGateError.missingTarget }
        // The enclosing gate establishes the study scope, including when its own operation is pending.
        try await RecoveryStudyGrantRestriction.lockStudy(studyID, team: team, on: transaction)
        guard let study = try await Study.find(studyID, on: transaction), study.$group.id == team else { throw RecoveryGateError.missingTarget }
        return study
    }

    private static func capture(
        _ grant: DelegationGrant, runtime: RecoveryMembershipRuntime, on transaction: any Database
    ) async throws -> RecoveryDelegationRevocation {
        guard let member = try await TeamMembershipRepository.lock(grant.grantorMembershipID, in: grant.groupID, on: transaction),
              member.member == grant.grantor else { throw RecoveryGateError.mismatch }
        let principal = try await runtime.principal(member.member, transaction)
        return try await .capture(grant, principalID: principal, on: transaction)
    }

    func journalRevocation(
        studyID: UUID, delegationID: UUID, access: DraftAccess, runtime: RecoveryMembershipRuntime
    ) async throws -> DelegationGrant {
        do {
            guard let study = try await studyRepository.find(id: studyID) else { throw ServerError.notFound("Study not found") }
            switch try await prepareJournalRevocation(study, id: delegationID, access: access, runtime: runtime) {
            case .complete(let grant): return grant
            case .registered(let record): return try await finishJournalRevocation(record, access: access, runtime: runtime)
            }
        } catch is RecoveryGateError {
            throw GroupService.recoveryUnavailable
        } catch is RecoveryJournalError {
            throw GroupService.recoveryUnavailable
        }
    }

    private func prepareRevocation(
        _ study: Study, id: UUID, access: DraftAccess, runtime: RecoveryMembershipRuntime, on transaction: any Database
    ) async throws -> RevocationPreparation {
        let current = try await Self.lockStudy(study.requireID(), team: study.$group.id, on: transaction)
        let (grant, audit) = try await authorizeRevocation(id, access: access, study: current, on: transaction)
        if grant.revokedAt != nil {
            try await Self.discloseRevocation(grant, audit: audit, on: transaction)
            return .complete(grant)
        }
        guard try await !DelegationRepository.hasRevocation(id: grant.id, on: transaction) else { throw RecoveryGateError.mismatch }
        return .restrict(try await Self.capture(grant, runtime: runtime, on: transaction))
    }

    private func verifyRequest(
        _ request: RecoveryDelegationRevocation, access: DraftAccess, runtime: RecoveryMembershipRuntime, on transaction: any Database
    ) async throws -> (DelegationGrant, AuditEvent.Context) {
        let study = try await Self.lockStudy(request.studyID, team: request.teamID, on: transaction)
        let (grant, audit) = try await authorizeRevocation(request.delegationID, access: access, study: study, on: transaction)
        guard try await Self.capture(grant, runtime: runtime, on: transaction) == request else { throw RecoveryGateError.mismatch }
        return (grant, audit)
    }

    private func prepareJournalRevocation(
        _ study: Study, id: UUID, access: DraftAccess, runtime: RecoveryMembershipRuntime
    ) async throws -> JournalPreparation {
        let gates = runtime.gates
        let studyID = try study.requireID()
        if let pending = try await gates.pendingStudy(studyID), !pending.sealed {
            guard case .delegation(let request) = pending.operation.request, request.studyID == studyID,
                  request.teamID == study.$group.id, request.delegationID == id else { throw RecoveryGateError.pending }
            try await gates.transaction { transaction, _ in
                _ = try await self.verifyRequest(request, access: access, runtime: runtime, on: transaction)
            }
            return .registered(pending)
        }
        let scopes = try RecoveryGateScopes(write: [.study(team: study.$group.id, study: studyID)])
        let prepare: @Sendable (any Database) async throws -> RevocationPreparation = { transaction in
            try await self.prepareRevocation(study, id: id, access: access, runtime: runtime, on: transaction)
        }
        switch try await gates.planRestriction(scopes, perform: prepare) {
        case .complete:
            // The disclosure audit must commit under the ordinary gate.
            guard case .complete(let grant) = try await gates.effect(scopes, perform: prepare) else { throw RecoveryGateError.mismatch }
            return .complete(grant)
        case .restrict(let request):
            let operation = try RecoveryGateOperation(id: UUID(), request: .delegation(request), scopes: scopes)
            let record = try await gates.register(operation) { transaction in
                guard case .restrict(let current) = try await prepare(transaction), current == request else { throw RecoveryGateError.mismatch }
            }
            return .registered(record)
        }
    }

    private func finishJournalRevocation(
        _ record: RecoveryGateRecord, access: DraftAccess, runtime: RecoveryMembershipRuntime
    ) async throws -> DelegationGrant {
        guard case .delegation(let request) = record.operation.request else { throw RecoveryGateError.mismatch }
        let reservation: RecoveryJournalReservation
        let result: RecoveryJournalResult
        if let committed = record.outbox, let existing = record.reservation {
            reservation = existing
            result = committed
        } else {
            reservation = try await runtime.reserve(record)
            do {
                result = try await decideRevocation(request, reservation: reservation, access: access, runtime: runtime)
            } catch RecoveryGateError.missingTarget {
                let rejected = try RecoveryJournalResult(reservation: reservation, outcome: .rejected)
                try await runtime.gates.rejectMissing(reservation, result: rejected)
                result = rejected
            }
        }
        guard case .delegationRevoked(let effect) = result.outcome else {
            try await runtime.seal(result, reservation: reservation)
            throw ServerError.conflict("Delegation revocation could not be applied")
        }
        let response = try await runtime.seal(result, reservation: reservation) { transaction in
            let (grant, audit) = try await self.verifyRequest(request, access: access, runtime: runtime, on: transaction)
            guard try await DelegationRepository.times(grant.id, on: transaction).revoked == effect.effectiveAtMicroseconds else {
                throw RecoveryGateError.mismatch
            }
            try await Self.discloseRevocation(grant, audit: audit, on: transaction, auditID: effect.auditID)
            return grant
        }
        guard let response else { throw RecoveryGateError.mismatch }
        return response
    }

    private func decideRevocation(
        _ request: RecoveryDelegationRevocation, reservation: RecoveryJournalReservation, access: DraftAccess, runtime: RecoveryMembershipRuntime
    ) async throws -> RecoveryJournalResult {
        try await runtime.gates.decide(reservation) { transaction in
            let authorized: (DelegationGrant, AuditEvent.Context)
            do {
                authorized = try await self.verifyRequest(request, access: access, runtime: runtime, on: transaction)
            } catch is ServerError {
                return .rejected
            }
            // An unexplained terminal state cannot prove an empty decision.
            guard authorized.0.revokedAt == nil else { throw RecoveryGateError.mismatch }
            let (_, effect) = try await Self.applyRevocation(authorized.0, audit: authorized.1, on: transaction)
            return .delegationRevoked(effect)
        }
    }
}
