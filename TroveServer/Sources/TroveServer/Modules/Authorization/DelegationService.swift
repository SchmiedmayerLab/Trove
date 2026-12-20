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
import SQLKit


/// Grant management only; operation permissions remain in AuthorizationService.
/// Grove installs dependencies before serving requests; no request mutates service state.
final class DelegationService: Module, @unchecked Sendable {
    @Dependency(AuthorizationService.self) var authorizationService
    @Dependency(StudyRepository.self) var studyRepository
    let clientPolicy: KeycloakClientPolicy
    let recovery: RecoveryMembershipMode

    init(clientPolicy: KeycloakClientPolicy = .production, recovery: RecoveryMembershipMode = .inactive) {
        self.clientPolicy = clientPolicy
        self.recovery = recovery
    }

    static func managementContext() throws -> AuthContext {
        let context = try AuthContext.checkIsResearcher()
        guard context.clientAccess == .interactive, context.delegationID == nil else { throw ServerError.forbidden }
        return context
    }

    static func applyRevocation(
        _ grant: DelegationGrant, audit: AuditEvent.Context, on transaction: any Database
    ) async throws -> (DelegationGrant, RecoveryDelegationEffect) {
        guard grant.revokedAt == nil, try await !DelegationRepository.hasRevocation(id: grant.id, on: transaction) else {
            throw RecoveryGateError.mismatch
        }
        let revoked = try await DelegationRepository.revoke(grant, at: max(Date(), grant.createdAt), on: transaction)
        guard let effective = try await DelegationRepository.times(grant.id, on: transaction).revoked else { throw RecoveryGateError.mismatch }
        let receipt = try await AuditRepository.recordMutation(.init(
            context: audit,
            action: .delegationRevoked,
            scope: .study(studyID: grant.studyID, groupID: grant.groupID),
            target: .init(id: grant.id, version: try await DelegationRepository.revocationVersion(revoked, on: transaction))
        ), on: transaction)
        return (revoked, .init(effectiveAtMicroseconds: effective, auditID: receipt.id))
    }

    static func discloseRevocation(
        _ grant: DelegationGrant, audit: AuditEvent.Context, on transaction: any Database, auditID: UUID? = nil
    ) async throws {
        try await DelegationRepository.verifyRevocation(grant, on: transaction, auditID: auditID)
        try await AuditRepository.recordDisclosureIntent(.init(
            context: audit,
            action: .delegationDisclosure,
            scope: .study(studyID: grant.studyID, groupID: grant.groupID),
            target: .init(id: grant.id)
        ), on: transaction)
    }

    func create(studyID: UUID, clientID: String, preset: DelegationPreset, expiresAt: Date) async throws -> DelegationGrant {
        let context = try Self.managementContext()
        guard clientPolicy.permitsDelegation(to: clientID) else { throw ServerError.badRequest("Client does not support draft delegation") }
        let now = Date()
        guard expiresAt > now, expiresAt.timeIntervalSince(now) <= 86_400 else {
            throw ServerError.badRequest("Delegation expiry must be within the next 24 hours")
        }
        let access = try await authorizationService.delegation.prepare(.apply, operation: .edit)
        return try await studyEffect(studyID: studyID) { transaction in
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
        return try await studyEffect(studyID: studyID) { transaction in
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
        _ = try Self.managementContext()
        let access = try await authorizationService.delegation.prepare(.apply, operation: .inspect)
        if case .active(let runtime) = recovery {
            return try await journalRevocation(studyID: studyID, delegationID: delegationID, access: access, runtime: runtime)
        }
        return try await studyEffect(studyID: studyID) { transaction in
            let study = try await self.studyRepository.lockStudy(id: studyID, on: transaction)
            let (grant, audit) = try await self.authorizeRevocation(delegationID, access: access, study: study, on: transaction)
            // Preserve the original revocation time and audit receipt on exact retries.
            guard grant.revokedAt == nil else {
                try await Self.discloseRevocation(grant, audit: audit, on: transaction)
                return grant
            }
            return try await Self.applyRevocation(grant, audit: audit, on: transaction).0
        }
    }

    func studyEffect<Value: Sendable>(
        studyID: UUID, perform: @escaping @Sendable (any Database) async throws -> Value
    ) async throws -> Value {
        guard let study = try await studyRepository.find(id: studyID) else { throw ServerError.notFound("Study not found") }
        let groupID = study.$group.id
        let locked: @Sendable (any Database) async throws -> Value = { transaction in
            guard try await TeamRows.lock(groupID, on: transaction) != nil,
                  try await Study.find(studyID, on: transaction)?.$group.id == groupID else { throw ServerError.notFound("Study not found") }
            return try await perform(transaction)
        }
        do {
            if case .active(let runtime) = recovery {
                let scopes = try RecoveryGateScopes(read: [.study(team: groupID, study: studyID)])
                return try await runtime.gates.effect(scopes, perform: locked)
            }
            return try await studyRepository.database.transaction { transaction in
                try await TeamRows.useReadCommitted(on: transaction)
                guard let sql = transaction as? any SQLDatabase, try await RecoveryWithdrawal.inactive(on: sql) else {
                    throw RecoveryGateError.inactive
                }
                return try await locked(transaction)
            }
        } catch is RecoveryGateError {
            throw GroupService.recoveryUnavailable
        }
    }

    func authorizeRevocation(
        _ id: UUID, access: DraftAccess, study: Study, on transaction: any Database
    ) async throws -> (DelegationGrant, AuditEvent.Context) {
        let audit = try await authorizationService.delegation.recheck(access, stage: .apply, study: study, on: transaction)
        let role = try await TeamAuthority.role(of: access.principal.actor, in: study.$group.id, on: transaction)
        guard let grant = try await DelegationRepository.find(id: id, studyID: study.requireID(), on: transaction),
              grant.groupID == study.$group.id, role == .admin || grant.grantor == access.principal.actor else { throw ServerError.forbidden }
        return (grant, audit)
    }
}
