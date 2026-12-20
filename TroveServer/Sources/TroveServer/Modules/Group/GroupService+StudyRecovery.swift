// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit


extension GroupService {
    enum StudyRestrictionIntent: Sendable {
        case revoke(UUID, AuthContext.StudyGrant)
        case replacePI(UUID, expectedPI: PrincipalInvestigatorTag?)

        var kind: AuthContext.StudyGrant {
            switch self {
            case .revoke(_, let kind): kind
            case .replacePI: .principalInvestigator
            }
        }

        func matches(_ bound: RecoveryStudyGrantRestriction) -> Bool {
            switch self {
            case let .revoke(id, kind):
                bound.grantID == id && bound.kind.rawValue == kind.rawValue && bound.replacementMembershipID == nil
            case let .replacePI(id, expected):
                bound.kind == .principalInvestigator && bound.replacementMembershipID == id && bound.grantID == expected?.grantID
                    && bound.studyID == expected?.studyID && bound.predecessorStateDigest == expected?.digest
            }
        }
    }

    struct StudyRestrictionResponse: Sendable {
        let grant: StudyAccessGrantRecord
        let created: Bool
    }

    private enum StudyRestrictionPlan: Sendable {
        case existing(StudyAccessGrantRecord)
        case insert(TeamMemberRecord)
        case restrict(RecoveryStudyGrantRestriction)
    }

    private enum StudyRestrictionPreparation: Sendable {
        case completed(StudyRestrictionResponse)
        case registered(RecoveryGateRecord)
    }

    private static func applyStudyRestriction(
        _ request: RecoveryStudyGrantRestriction, actor: AuditEvent.Context, runtime: RecoveryMembershipRuntime, on transaction: any Database
    ) async throws -> RecoveryJournalResult.Outcome {
        guard let grant = try await StudyAccessRepository.lock(request.grantID, study: request.studyID, on: transaction),
              grant.revokedAt == nil else { throw RecoveryGateError.mismatch }
        _ = try await StudyAccessRepository.revoke(grant, by: actor.actor, on: transaction)
        let audit = try await recordStudyAccess(.studyAccessRevoked, grant, actor: actor, on: transaction)
        let replacement: RecoveryStudyGrantEffect.Replacement?
        if let id = request.replacementMembershipID {
            guard let member = try await TeamMembershipRepository.lock(id, in: request.teamID, on: transaction),
                  member.removedAt == nil else { throw RecoveryGateError.mismatch }
            let next = try await StudyAccessRepository.insert(
                .principalInvestigator, study: request.studyID, for: member, by: actor.actor, on: transaction
            )
            let receipt = try await recordStudyAccess(.studyAccessGranted, next, actor: actor, on: transaction)
            let grantedAt = try await RecoveryStudyGrantRestriction.time(next.id, revoked: false, on: transaction)
            let principal = try await runtime.principal(member.member, transaction)
            replacement = .init(grantID: next.id, principalID: principal, grantedAtMicroseconds: grantedAt, auditID: receipt.id)
        } else {
            replacement = nil
        }
        let revokedAt = try await RecoveryStudyGrantRestriction.time(grant.id, revoked: true, on: transaction)
        return .studyGrantRevoked(.init(effectiveAtMicroseconds: revokedAt, auditID: audit.id, replacement: replacement))
    }

    private static func studyRestrictionResponse(
        _ request: RecoveryStudyGrantRestriction, effect: RecoveryStudyGrantEffect, runtime: RecoveryMembershipRuntime, on transaction: any Database
    ) async throws -> StudyRestrictionResponse {
        guard let grant = try await StudyAccessRepository.lock(request.grantID, study: request.studyID, on: transaction),
              grant.groupID == request.teamID, grant.membershipID == request.membershipID, grant.kind.rawValue == request.kind.rawValue,
              try await RecoveryStudyGrantRestriction.time(grant.id, revoked: false, on: transaction) == request.grantedAtMicroseconds,
              try await RecoveryStudyGrantRestriction.time(grant.id, revoked: true, on: transaction) == effect.effectiveAtMicroseconds else {
            throw RecoveryGateError.mismatch
        }
        try await RecoveryStudyGrantRestriction.verifyAudit(effect.auditID, grant: grant, revoked: true, on: transaction)
        if let replacement = effect.replacement {
            guard let membership = request.replacementMembershipID,
                  let member = try await TeamMembershipRepository.lock(membership, in: request.teamID, on: transaction),
                  try await runtime.principal(member.member, transaction) == replacement.principalID,
                  let next = try await StudyAccessRepository.lock(replacement.grantID, study: request.studyID, on: transaction),
                  next.groupID == request.teamID, next.membershipID == request.replacementMembershipID,
                  next.kind == .principalInvestigator, next.revokedAt == nil,
                  try await RecoveryStudyGrantRestriction.time(next.id, revoked: false, on: transaction) == replacement.grantedAtMicroseconds else {
                throw RecoveryGateError.mismatch
            }
            try await RecoveryStudyGrantRestriction.verifyAudit(replacement.auditID, grant: next, revoked: false, on: transaction)
            return .init(grant: next, created: true)
        }
        return .init(grant: grant, created: false)
    }

    func restrictStudyGrant(
        _ intent: StudyRestrictionIntent, access: StudyAccessAdministration, runtime: RecoveryMembershipRuntime
    ) async throws -> StudyRestrictionResponse {
        do {
            switch try await prepareStudyRestriction(intent, access: access, runtime: runtime) {
            case .completed(let response):
                return response
            case .registered(let record):
                return try await finishStudyRestriction(record, intent: intent, access: access, runtime: runtime)
            }
        } catch is RecoveryGateError {
            throw Self.recoveryUnavailable
        } catch is RecoveryJournalError {
            throw Self.recoveryUnavailable
        }
    }

    private func planStudyRestriction(
        _ intent: StudyRestrictionIntent, access: StudyAccessAdministration, runtime: RecoveryMembershipRuntime, on transaction: any Database
    ) async throws -> StudyRestrictionPlan {
        _ = try await authorizationService.authorizeStudyAccess(access, kind: intent.kind, on: transaction, isolationEstablished: true)
        let (study, team) = (access.studyID, access.groupID)
        try await RecoveryStudyGrantRestriction.lockStudy(study, team: team, on: transaction)
        let target: StudyAccessGrantRecord
        let replacement: UUID?
        let predecessorStateDigest: String?
        switch intent {
        case .revoke(let id, _):
            guard let grant = try await StudyAccessRepository.lock(id, study: study, on: transaction) else {
                throw RecoveryGateError.missingTarget
            }
            guard grant.groupID == team, grant.kind == intent.kind else { throw RecoveryGateError.mismatch }
            if grant.revokedAt != nil {
                return .existing(grant)
            }
            target = grant
            replacement = nil
            predecessorStateDigest = nil
        case let .replacePI(membership, expected):
            guard let member = try await TeamMembershipRepository.lock(membership, in: team, on: transaction),
                  member.removedAt == nil else { throw ServerError.conflict("The membership is unavailable") }
            let holders = try await StudyAccessRepository.lockActive(study: study, kind: .principalInvestigator, membership: nil, on: transaction)
            try await Self.requirePIExpectation(expected, study: study, writer: runtime.gates.writer, on: transaction)
            guard let previous = holders.first else {
                return .insert(member)
            }
            if previous.membershipID == membership {
                return .existing(previous)
            }
            target = previous
            replacement = membership
            predecessorStateDigest = expected?.digest
        }
        guard let member = try await TeamMembershipRepository.lock(target.membershipID, in: team, on: transaction),
              member.removedAt == nil, let kind = RecoveryMembershipEffect.GrantRevocation.Kind(rawValue: target.kind.rawValue) else {
            throw RecoveryGateError.mismatch
        }
        let principal = try await runtime.principal(member.member, transaction)
        let grantedAt = try await RecoveryStudyGrantRestriction.time(target.id, revoked: false, on: transaction)
        return .restrict(.init(
            teamID: team,
            studyID: study,
            grantID: target.id,
            membershipID: target.membershipID,
            principalID: principal,
            kind: kind,
            grantedAtMicroseconds: grantedAt,
            replacementMembershipID: replacement,
            predecessorStateDigest: predecessorStateDigest
        ))
    }

    private func prepareStudyRestriction(
        _ intent: StudyRestrictionIntent, access: StudyAccessAdministration, runtime: RecoveryMembershipRuntime
    ) async throws -> StudyRestrictionPreparation {
        let gates = runtime.gates
        if let pending = try await gates.pendingStudy(access.studyID), !pending.sealed {
            guard case .studyGrant(let request) = pending.operation.request, request.teamID == access.groupID,
                  request.studyID == access.studyID, intent.matches(request) else { throw RecoveryGateError.pending }
            try await gates.transaction { transaction, _ in
                _ = try await self.authorizationService.authorizeStudyAccess(
                    access, kind: intent.kind, on: transaction, isolationEstablished: true
                )
            }
            return .registered(pending)
        }
        let scopes = try RecoveryGateScopes(write: [.study(team: access.groupID, study: access.studyID)])
        let plan = try await gates.planRestriction(scopes) { transaction in
            try await self.planStudyRestriction(intent, access: access, runtime: runtime, on: transaction)
        }
        guard case .restrict(let request) = plan else {
            if case .existing(let grant) = plan {
                return .completed(.init(grant: grant, created: false))
            }
            // Creating a first PI is an ordinary grant. Recheck the roster under the mutation gate.
            return try await gates.effect(scopes) { transaction in
                guard case .insert(let member) = try await self.planStudyRestriction(
                    intent, access: access, runtime: runtime, on: transaction
                ) else { throw RecoveryGateError.mismatch }
                let grant = try await StudyAccessRepository.insert(
                    intent.kind, study: access.studyID, for: member, by: access.actor.actor, on: transaction
                )
                try await Self.recordStudyAccess(.studyAccessGranted, grant, actor: access.actor, on: transaction)
                return .completed(.init(grant: grant, created: true))
            }
        }
        let operation = try RecoveryGateOperation(id: UUID(), request: .studyGrant(request), scopes: scopes)
        let record = try await gates.register(operation) { transaction in
            guard case .restrict(let current) = try await self.planStudyRestriction(intent, access: access, runtime: runtime, on: transaction),
                  current == request else { throw RecoveryGateError.mismatch }
        }
        return .registered(record)
    }

    private func finishStudyRestriction(
        _ record: RecoveryGateRecord, intent: StudyRestrictionIntent, access: StudyAccessAdministration, runtime: RecoveryMembershipRuntime
    ) async throws -> StudyRestrictionResponse {
        guard case .studyGrant(let request) = record.operation.request else { throw RecoveryGateError.mismatch }
        let reservation: RecoveryJournalReservation
        let result: RecoveryJournalResult
        if let committed = record.outbox, let existing = record.reservation {
            reservation = existing
            result = committed
        } else {
            reservation = try await runtime.reserve(record)
            do {
                result = try await decideStudyRestriction(request, intent: intent, access: access, runtime: runtime, reservation: reservation)
            } catch RecoveryGateError.missingTarget {
                let rejected = try RecoveryJournalResult(reservation: reservation, outcome: .rejected)
                try await runtime.gates.rejectMissing(reservation, result: rejected)
                result = rejected
            }
        }
        guard case .studyGrantRevoked(let effect) = result.outcome else {
            try await runtime.seal(result, reservation: reservation)
            throw ServerError.conflict("The study restriction could not be applied")
        }
        let response = try await runtime.seal(result, reservation: reservation) { transaction in
            _ = try await self.authorizationService.authorizeStudyAccess(access, kind: intent.kind, on: transaction, isolationEstablished: true)
            guard let member = try await TeamMembershipRepository.lock(request.membershipID, in: request.teamID, on: transaction),
                  try await runtime.principal(member.member, transaction) == request.principalID else { throw RecoveryGateError.mismatch }
            return try await Self.studyRestrictionResponse(request, effect: effect, runtime: runtime, on: transaction)
        }
        guard let response else { throw RecoveryGateError.mismatch }
        return response
    }

    private func decideStudyRestriction(
        _ request: RecoveryStudyGrantRestriction,
        intent: StudyRestrictionIntent,
        access: StudyAccessAdministration,
        runtime: RecoveryMembershipRuntime,
        reservation: RecoveryJournalReservation
    ) async throws -> RecoveryJournalResult {
        try await runtime.gates.decide(reservation) { transaction in
            do {
                guard case .restrict(let current) = try await self.planStudyRestriction(
                    intent, access: access, runtime: runtime, on: transaction
                ), current == request else { return .rejected }
            } catch is ServerError {
                return .rejected
            }
            return try await Self.applyStudyRestriction(request, actor: access.actor, runtime: runtime, on: transaction)
        }
    }
}
