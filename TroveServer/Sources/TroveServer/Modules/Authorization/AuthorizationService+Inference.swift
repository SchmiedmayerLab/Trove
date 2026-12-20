//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Fluent
import Foundation


/// A fresh interactive identity snapshot bound to one connection permission and group.
struct InferenceConnectionAccess: Sendable {
    enum Permission: Sendable {
        case readMetadata
        case manageCredentials
        case approvePolicy
        case checkConnection

        /// The team role each permission requires. A researcher who holds the study-editor or principal-investigator
        /// grant on a study of the team also approves and revokes a connection's policy.
        var groupRole: AuthContext.GroupRole {
            self == .readMetadata ? .researcher : .admin
        }
    }

    fileprivate let groupID: UUID
    fileprivate let permission: Permission
    fileprivate let context: AuthContext
    fileprivate let authority: GrantorAuthority
    fileprivate let preparedAt: Date
}


extension AuthorizationService {
    /// Whether a member with `role` holds `permission`, reading the member's study grants on `database` for a policy
    /// approval.
    private static func permits(
        _ permission: InferenceConnectionAccess.Permission,
        role: AuthContext.GroupRole,
        of actor: AuditActor,
        in groupID: UUID,
        on database: any Database
    ) async throws -> Bool {
        if role >= permission.groupRole {
            return true
        }
        guard permission == .approvePolicy else {
            return false
        }
        let grants = try await TeamAuthority.studyGrants(of: actor, group: groupID, study: nil, on: database)
        for study in grants.keys.sorted() where grants[study]?.isDisjoint(with: AuthContext.StudyGrant.studyEditing) == false {
            do {
                try await RecoveryStudyGrantRestriction.requireAvailable(study, on: database)
                let current = try await TeamAuthority.studyGrants(of: actor, group: groupID, study: study, on: database)[study] ?? []
                if !current.isDisjoint(with: AuthContext.StudyGrant.studyEditing) {
                    return true
                }
            } catch RecoveryGateError.pending {
                continue
            }
        }
        return false
    }

    /// Fetch live identity before taking a database lock or contacting the credential store. A caller without an
    /// active team membership causes no read of the identity service; the transaction checks the team's role.
    func prepareInferenceConnectionAccess(
        _ permission: InferenceConnectionAccess.Permission, groupID: UUID
    ) async throws -> InferenceConnectionAccess {
        let preparedAt = Date()
        let context = try AuthContext.checkIsResearcher()
        guard context.isTeamMember, context.delegationID == nil, let expiry = context.tokenExpiresAt, expiry > preparedAt else {
            throw ServerError.forbidden
        }
        let authority = try await grantorAuthority.fetch(context.auditContext.actor)
        try Task.checkCancellation()
        return InferenceConnectionAccess(
            groupID: groupID, permission: permission, context: context, authority: authority, preparedAt: preparedAt
        )
    }

    /// Retains the interactive identity when the transaction executes on a database worker.
    func refreshInferenceConnectionAccess(_ access: InferenceConnectionAccess) async throws -> InferenceConnectionAccess {
        try await AuthContext.$current.withValue(access.context) {
            try await prepareInferenceConnectionAccess(access.permission, groupID: access.groupID)
        }
    }

    /// Called in the same transaction as the protected connection operation.
    func authorizeInferenceConnection(
        _ access: InferenceConnectionAccess,
        permission: InferenceConnectionAccess.Permission,
        groupID: UUID,
        on transaction: any Database
    ) async throws -> AuditEvent.Context {
        guard transaction.inTransaction else { throw AuditError.transactionRequired }
        guard access.groupID == groupID, access.permission == permission else { throw ServerError.forbidden }
        let now = Date()
        let context = access.context
        let age = now.timeIntervalSince(access.preparedAt)
        guard (0...30).contains(age), let expiry = context.tokenExpiresAt, expiry > now,
              access.authority.isEnabledAccount(of: context.auditContext.actor),
              let role = try await TeamAuthority.role(of: context.auditContext.actor, in: groupID, on: transaction),
              try await Self.permits(permission, role: role, of: context.auditContext.actor, in: groupID, on: transaction) else {
            throw ServerError.forbidden
        }
        return context.auditContext
    }
}
