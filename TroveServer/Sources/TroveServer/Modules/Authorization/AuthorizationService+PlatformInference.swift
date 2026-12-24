//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation


struct PlatformInferenceAccess: Sendable {
    fileprivate let context: AuthContext
    fileprivate let expiry: Date
    fileprivate let startedAt: Date

    func currentActor() throws -> AuditEvent.Context {
        try Task.checkCancellation()
        let now = Date()
        guard expiry > now, (0...DelegationAuthority.freshness).contains(now.timeIntervalSince(startedAt)) else {
            throw ServerError.forbidden
        }
        return context.auditContext
    }
}


extension AuthorizationService {
    /// Authorizes a read of platform inference settings using the deployment's configured realm role.
    func authorizePlatformInference(role: String?) async throws -> AuditEvent.Context {
        try await preparePlatformInference(role: role).currentActor()
    }

    func preparePlatformInference(role: String?) async throws -> PlatformInferenceAccess {
        try await preparePlatformInference(role: role, context: AuthContext.requireCurrent())
    }

    /// Refreshes the live role from the verified identity captured before entering Fluent.
    func refreshPlatformInference(_ access: PlatformInferenceAccess, role: String?) async throws -> PlatformInferenceAccess {
        try await preparePlatformInference(role: role, context: access.context)
    }

    func preparePlatformInference(role: String?, context: AuthContext) async throws -> PlatformInferenceAccess {
        let startedAt = Date()
        guard context.clientAccess == .interactive, context.delegationID == nil,
              let expiry = context.tokenExpiresAt, expiry > startedAt,
              let role, !role.isEmpty,
              context.roles.contains(where: { $0.utf8.elementsEqual(role.utf8) }) else {
            throw ServerError.forbidden
        }

        let actor = context.auditContext.actor
        let authority = try await platformAuthority.fetch(actor)
        try Task.checkCancellation()

        guard authority.enabled,
              authority.issuer.utf8.elementsEqual(actor.issuer.utf8),
              authority.subject.utf8.elementsEqual(actor.subject.utf8),
              authority.roles.contains(where: { $0.utf8.elementsEqual(role.utf8) }) else {
            throw ServerError.forbidden
        }
        let access = PlatformInferenceAccess(context: context, expiry: expiry, startedAt: startedAt)
        _ = try access.currentActor()
        return access
    }
}
