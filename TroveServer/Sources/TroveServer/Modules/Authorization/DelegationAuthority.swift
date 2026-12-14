//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Fluent
import Foundation


/// The one authority check for study draft work. Admission, execution, applying a change and
/// disclosing a result each prepare fresh access and recheck it in the study-locked transaction
/// that performs the effect, so revocation and removed permissions fence every later stage.
///
/// Remote identity reads happen in `prepare`, before the study lock. Their observed decision cannot
/// be atomic with the application database; the persisted grant check in `recheck` is.
struct DelegationAuthority: Sendable {
    enum Stage: String, Sendable, CaseIterable {
        /// A request asks for work to be accepted, for example a queued job.
        case admission
        /// The work runs, either within the request or later as the principal recorded at admission.
        case execution
        /// A change is written.
        case apply
        /// A result is released to the caller.
        case disclosure
    }

    /// The verified identity performing the work. Captured from authentication at admission;
    /// queued work executes as this principal and never takes it from a request body.
    struct Principal: Sendable, Equatable {
        let actor: AuditActor
        let executingClientID: String
        let access: KeycloakClientPolicy.Access
        let delegationID: UUID?
        /// The deployment's configured researcher role when the principal was captured.
        let researcherRole: String

        init(_ context: AuthContext) throws {
            guard let clientID = context.executingClientID, !clientID.isEmpty,
                  (context.clientAccess == .delegatedDraft) == (context.delegationID != nil) else {
                throw ServerError.forbidden
            }
            actor = context.auditContext.actor
            executingClientID = clientID
            access = context.clientAccess
            delegationID = context.delegationID
            researcherRole = context.researcherRole
        }
    }

    /// A prepared decision is valid only this long; later stages and queued work prepare again.
    static let freshness: TimeInterval = 30

    let grantorAuthority: GrantorAuthorityProvider

    private static func hasGroupRole(_ role: AuthContext.GroupRole, context: AuthContext, groupName: String, exact: Bool) -> Bool {
        if exact {
            return context.hasExactGroupRole(role, groupName: groupName)
        }
        return context.groupMemberships[groupName].map { $0 >= role } == true
    }

    /// Prepare request-bound access from the verified token of the current request.
    func prepare(_ stage: Stage, operation: DraftPermission, requireLiveAuthority: Bool = false) async throws -> DraftAccess {
        try await prepare(stage, operation: operation, requireLiveAuthority: requireLiveAuthority, context: AuthContext.requireCurrent())
    }

    /// Refresh live identity using the verified request captured before crossing a transaction.
    func prepare(
        _ stage: Stage, operation: DraftPermission, requireLiveAuthority: Bool, context: AuthContext
    ) async throws -> DraftAccess {
        let preparedAt = Date()
        let principal = try Principal(context)
        guard context.roles.contains(context.researcherRole),
              context.tokenExpiresAt.map({ $0 > preparedAt }) ?? true else { throw ServerError.forbidden }
        let authority: GrantorAuthority?
        switch principal.access {
        case .interactive:
            // Publication is consequential and requires the administrator's current authority.
            authority = operation == .publish || requireLiveAuthority ? try await grantorAuthority.fetch(principal.actor) : nil
        case .delegatedDraft:
            guard operation != .publish else { throw ServerError.forbidden }
            authority = try await grantorAuthority.fetch(principal.actor)
        }
        try Task.checkCancellation()
        return DraftAccess(
            stage: stage,
            principal: principal,
            operation: operation,
            authority: authority,
            request: context,
            applicationRevision: context.auditContext.applicationRevision,
            preparedAt: preparedAt
        )
    }

    /// Prepare execution of queued work as the principal recorded at its admission. No token vouches
    /// for this principal, so its current identity-provider authority is always read, and publication
    /// is never executed from a queue.
    func prepareQueued(_ principal: Principal, operation: DraftPermission, applicationRevision: String?) async throws -> DraftAccess {
        let preparedAt = Date()
        guard operation != .publish else { throw ServerError.forbidden }
        let authority = try await grantorAuthority.fetch(principal.actor)
        try Task.checkCancellation()
        return DraftAccess(
            stage: .execution,
            principal: principal,
            operation: operation,
            authority: authority,
            request: nil,
            applicationRevision: applicationRevision,
            preparedAt: preparedAt
        )
    }

    /// Recheck prepared access for its stage on the transaction that holds `StudyRepository.lockStudy`
    /// through the effect, its mandatory audit and commit. A grant ID selects a persisted grant;
    /// only this check grants authority. Returns the verified audit context for the effect.
    func recheck(
        _ access: DraftAccess, stage: Stage, study: Study, on transaction: any Database, requireStableTeamIdentity: Bool = false
    ) async throws -> AuditEvent.Context {
        guard transaction.inTransaction else { throw AuditError.transactionRequired }
        let now = Date()
        let age = now.timeIntervalSince(access.preparedAt)
        let principal = access.principal
        guard access.stage == stage, age >= 0, age <= Self.freshness,
              let group = try await Group.find(study.$group.id, on: transaction) else { throw ServerError.forbidden }
        let required: AuthContext.GroupRole = access.operation == .publish ? .admin : .researcher
        var audit: AuditEvent.Context
        if let context = access.request {
            let hasRole = requireStableTeamIdentity
                ? context.roles.contains { $0.utf8.elementsEqual(principal.researcherRole.utf8) }
                : context.roles.contains(principal.researcherRole)
            guard context.tokenExpiresAt.map({ $0 > now }) ?? true, hasRole else {
                throw ServerError.forbidden
            }
            if principal.access == .interactive {
                guard Self.hasGroupRole(required, context: context, groupName: group.name, exact: requireStableTeamIdentity) else {
                    throw ServerError.forbidden
                }
            }
            audit = context.auditContext
        } else {
            // Only execution runs without the request that admitted it.
            guard stage == .execution, access.operation != .publish else { throw ServerError.forbidden }
            audit = .init(
                actor: principal.actor,
                executingClientID: principal.executingClientID,
                delegationID: principal.delegationID,
                applicationRevision: access.applicationRevision
            )
        }
        if principal.access == .delegatedDraft {
            guard access.operation != .publish, let delegationID = principal.delegationID,
                  let grant = try await DelegationRepository.find(id: delegationID, studyID: study.requireId(), on: transaction),
                  grant.revokedAt == nil, grant.expiresAt > now, grant.createdAt <= now,
                  grant.clientID == principal.executingClientID,
                  grant.grantor.issuer == principal.actor.issuer, grant.grantor.subject == principal.actor.subject,
                  grant.preset.permissions.contains(access.operation) else { throw ServerError.forbidden }
            audit.initiator = grant.grantor
        }
        if requireStableTeamIdentity || principal.access == .delegatedDraft || access.request == nil
            || access.operation == .publish || access.authority != nil {
            try checkCurrentAuthority(
                access.authority, principal: principal, group: group, role: required, requireStableTeamIdentity: requireStableTeamIdentity
            )
        }
        return audit
    }

    private func checkCurrentAuthority(
        _ authority: GrantorAuthority?, principal: Principal, group: Group, role: AuthContext.GroupRole, requireStableTeamIdentity: Bool
    ) throws {
        guard let authority, authority.enabled, authority.issuer == principal.actor.issuer, authority.subject == principal.actor.subject,
              authority.roles.contains(principal.researcherRole) else { throw ServerError.forbidden }
        if requireStableTeamIdentity {
            guard authority.issuer.utf8.elementsEqual(principal.actor.issuer.utf8),
                  authority.subject.utf8.elementsEqual(principal.actor.subject.utf8),
                  authority.roles.contains(where: { $0.utf8.elementsEqual(principal.researcherRole.utf8) }),
                  authority.hasLiveGroupRole(role, group: group) else { throw ServerError.forbidden }
            return
        }
        let current = AuthContext(
            issuer: authority.issuer,
            subject: authority.subject,
            email: "",
            roles: authority.roles,
            groups: authority.groups,
            researcherRole: principal.researcherRole,
            participantRole: ""
        )
        guard Self.hasGroupRole(role, context: current, groupName: group.name, exact: false) else { throw ServerError.forbidden }
    }
}


extension AuthorizationService {
    /// Every draft operation authorizes through this primitive at each of its stages.
    var delegation: DelegationAuthority {
        .init(grantorAuthority: grantorAuthority)
    }
}
