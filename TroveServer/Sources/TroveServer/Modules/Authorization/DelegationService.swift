//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Fluent
import Foundation
import Grove


/// Grant management only; operation permissions remain in AuthorizationService.
/// Grove installs dependencies before serving requests; no request mutates service state.
final class DelegationService: Module, @unchecked Sendable {
    @Dependency(AuthorizationService.self) var authorizationService
    @Dependency(StudyRepository.self) var studyRepository
    let clientPolicy: KeycloakClientPolicy

    init(clientPolicy: KeycloakClientPolicy = .production) {
        self.clientPolicy = clientPolicy
    }

    private static func managementContext() throws -> AuthContext {
        let context = try AuthContext.checkIsResearcher()
        guard context.clientAccess == .interactive, context.delegationID == nil else { throw ServerError.forbidden }
        return context
    }

    func create(studyID: UUID, clientID: String, preset: DelegationPreset, expiresAt: Date) async throws -> DelegationGrant {
        let context = try Self.managementContext()
        guard clientPolicy.permitsDelegation(to: clientID) else { throw ServerError.badRequest("Client does not support draft delegation") }
        let now = Date()
        guard expiresAt > now, expiresAt.timeIntervalSince(now) <= 86_400 else {
            throw ServerError.badRequest("Delegation expiry must be within the next 24 hours")
        }
        let access = try await authorizationService.delegation.prepare(.apply, operation: .edit)
        return try await studyRepository.database.transaction { transaction in
            try await TeamRows.useReadCommitted(on: transaction)
            let study = try await self.studyRepository.lockStudy(id: studyID, on: transaction)
            let audit = try await self.authorizationService.delegation.recheck(access, stage: .apply, study: study, on: transaction)
            guard let membership = try await TeamAuthority.membership(of: context.auditContext.actor, in: study.$group.id, on: transaction) else {
                throw ServerError.forbidden
            }
            let created = max(Date(), membership.since)
            guard expiresAt > created else { throw ServerError.badRequest("Delegation expiry must be in the future") }
            let grant = DelegationGrant(
                id: UUID(),
                studyID: studyID,
                groupID: study.$group.id,
                grantorMembershipID: membership.id,
                grantor: context.auditContext.actor,
                clientID: clientID,
                preset: preset,
                createdAt: created,
                expiresAt: expiresAt
            )
            try await DelegationRepository.create(grant, on: transaction)
            try await AuditRepository.recordMutation(.init(
                context: audit,
                action: .delegationCreated,
                scope: .study(studyID: studyID, groupID: study.$group.id),
                target: .init(id: grant.id)
            ), on: transaction)
            return grant
        }
    }

    func list(studyID: UUID, before: UUID? = nil, limit: Int = 50) async throws -> DelegationPage {
        let context = try Self.managementContext()
        let access = try await authorizationService.delegation.prepare(.disclosure, operation: .inspect)
        return try await studyRepository.database.transaction { transaction in
            try await TeamRows.useReadCommitted(on: transaction)
            let study = try await self.studyRepository.lockStudy(id: studyID, on: transaction)
            let audit = try await self.authorizationService.delegation.recheck(access, stage: .disclosure, study: study, on: transaction)
            let role = try await TeamAuthority.role(of: context.auditContext.actor, in: study.$group.id, on: transaction)
            let owner = role == .admin ? nil : context.auditContext.actor
            let page = try await DelegationRepository.list(studyID: studyID, owner: owner, before: before, limit: limit, on: transaction)
            try await AuditRepository.recordDisclosureIntent(.init(
                context: audit,
                action: .delegationDisclosure,
                scope: .study(studyID: studyID, groupID: study.$group.id),
                target: .init(id: studyID)
            ), on: transaction)
            return page
        }
    }

    /// The grantor revokes its own delegation, also after losing edit access; an administrator of the study's team
    /// revokes every delegation.
    func revoke(studyID: UUID, delegationID: UUID) async throws -> DelegationGrant {
        let context = try Self.managementContext()
        let access = try await authorizationService.delegation.prepare(.apply, operation: .inspect)
        return try await studyRepository.database.transaction { transaction in
            try await TeamRows.useReadCommitted(on: transaction)
            let study = try await self.studyRepository.lockStudy(id: studyID, on: transaction)
            let audit = try await self.authorizationService.delegation.recheck(access, stage: .apply, study: study, on: transaction)
            let role = try await TeamAuthority.role(of: context.auditContext.actor, in: study.$group.id, on: transaction)
            guard let grant = try await DelegationRepository.find(id: delegationID, studyID: studyID, on: transaction),
                  role == .admin || (grant.grantor.issuer == context.issuer && grant.grantor.subject == context.subject) else {
                throw ServerError.forbidden
            }
            // Preserve the original revocation time and audit receipt on exact retries.
            guard grant.revokedAt == nil else {
                try await AuditRepository.recordDisclosureIntent(.init(
                    context: audit,
                    action: .delegationDisclosure,
                    scope: .study(studyID: studyID, groupID: study.$group.id),
                    target: .init(id: grant.id)
                ), on: transaction)
                return grant
            }
            let revoked = try await DelegationRepository.revoke(grant, at: max(Date(), grant.createdAt), on: transaction)
            try await AuditRepository.recordMutation(.init(
                context: audit,
                action: .delegationRevoked,
                scope: .study(studyID: studyID, groupID: study.$group.id),
                target: .init(id: grant.id)
            ), on: transaction)
            return revoked
        }
    }
}
