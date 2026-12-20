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
/// The account state is read from the identity service in `prepare`, before the study lock, and cannot be
/// atomic with the application database. The team role, study grants and delegation grant are read in `recheck`
/// on the locked transaction, so a removal that committed before the lock fences the effect.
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

        init(_ context: AuthContext) throws {
            guard context.realm == .researcher, let clientID = context.executingClientID, !clientID.isEmpty,
                  (context.clientAccess == .delegatedDraft) == (context.delegationID != nil) else {
                throw ServerError.forbidden
            }
            actor = context.auditContext.actor
            executingClientID = clientID
            access = context.clientAccess
            delegationID = context.delegationID
        }
    }

    /// A prepared decision is valid only this long; later stages and queued work prepare again.
    static let freshness: TimeInterval = 30

    let grantorAuthority: GrantorAuthorityProvider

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
        guard context.tokenExpiresAt.map({ $0 > preparedAt }) ?? true else { throw ServerError.forbidden }
        let authority: GrantorAuthority?
        switch principal.access {
        case .interactive:
            // Publication is consequential and requires the publisher's account to be enabled now.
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
    /// for this principal, so its account is always read, and publication is never executed from a queue.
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
    func recheck(_ access: DraftAccess, stage: Stage, study: Study, on transaction: any Database) async throws -> AuditEvent.Context {
        guard transaction.inTransaction else { throw AuditError.transactionRequired }
        let now = Date()
        let age = now.timeIntervalSince(access.preparedAt)
        let principal = access.principal
        guard access.stage == stage, age >= 0, age <= Self.freshness else { throw ServerError.forbidden }
        // Delegated and queued work act with the grantor's membership and grants; they are read on this transaction.
        guard let membership = try await TeamAuthority.membership(of: principal.actor, in: study.$group.id, on: transaction) else {
            throw ServerError.forbidden
        }
        try await Self.requireAccess(to: access.operation, study: study, of: principal.actor, on: transaction)
        var audit: AuditEvent.Context
        if let context = access.request {
            guard context.tokenExpiresAt.map({ $0 > now }) ?? true else { throw ServerError.forbidden }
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
                  // A delegation from before the grantor's current membership ended with the earlier membership.
                  grant.revokedAt == nil, grant.expiresAt > now, grant.createdAt <= now, grant.createdAt >= membership.since,
                  grant.groupID == study.$group.id, grant.grantorMembershipID == membership.id,
                  try await !DelegationRepository.hasRevocation(id: delegationID, on: transaction),
                  grant.clientID == principal.executingClientID,
                  grant.grantor.issuer == principal.actor.issuer, grant.grantor.subject == principal.actor.subject,
                  grant.preset.permissions.contains(access.operation) else { throw ServerError.forbidden }
            audit.initiator = grant.grantor
        }
        if principal.access == .delegatedDraft || access.request == nil || access.operation == .publish || access.authority != nil {
            guard let authority = access.authority, authority.isEnabledAccount(of: principal.actor) else { throw ServerError.forbidden }
        }
        return audit
    }
}


extension DelegationAuthority {
    /// Every member of the study's team inspects the draft; changing, validating and publishing it require edit access.
    private static func requireAccess(
        to operation: DraftPermission, study: Study, of actor: AuditActor, on transaction: any Database
    ) async throws {
        if operation != .inspect {
            try await AuthorizationService.requireStudyEditAccess(study, of: actor, on: transaction)
        }
    }
}


extension AuthorizationService {
    /// Every draft operation authorizes through this primitive at each of its stages.
    var delegation: DelegationAuthority {
        .init(grantorAuthority: grantorAuthority)
    }
}
