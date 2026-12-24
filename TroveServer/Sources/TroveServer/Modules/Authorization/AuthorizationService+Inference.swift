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
    /// Fetch live identity before taking a database lock or contacting the credential store.
    func prepareInferenceConnectionAccess(
        _ permission: InferenceConnectionAccess.Permission, groupID: UUID
    ) async throws -> InferenceConnectionAccess {
        let preparedAt = Date()
        let context = try AuthContext.checkIsResearcher()
        guard context.delegationID == nil, let expiry = context.tokenExpiresAt, expiry > preparedAt,
              context.roles.contains(where: { $0.utf8.elementsEqual(context.researcherRole.utf8) }) else {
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
        guard access.groupID == groupID, access.permission == permission,
              let group = try await Group.find(groupID, on: transaction) else { throw ServerError.forbidden }
        let now = Date()
        let context = access.context
        let age = now.timeIntervalSince(access.preparedAt)
        guard (0...30).contains(age), let expiry = context.tokenExpiresAt, expiry > now,
              context.hasExactGroupRole(permission.groupRole, groupName: group.name),
              permission != .approvePolicy || context.isExactPrincipalInvestigator(groupName: group.name) else {
            throw ServerError.forbidden
        }
        let authority = access.authority
        guard authority.enabled,
              authority.issuer.utf8.elementsEqual(context.issuer.utf8), authority.subject.utf8.elementsEqual(context.subject.utf8),
              authority.roles.contains(where: { $0.utf8.elementsEqual(context.researcherRole.utf8) }),
              authority.hasLiveGroupRole(permission.groupRole, group: group),
              permission != .approvePolicy || authority.isLivePrincipalInvestigator(group: group) else {
            throw ServerError.forbidden
        }
        return context.auditContext
    }
}
