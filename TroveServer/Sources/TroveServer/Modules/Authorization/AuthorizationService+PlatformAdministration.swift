//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import Vapor


struct PlatformAdministrationAccess: Sendable {
    fileprivate enum Authority: Sendable {
        case administrator(context: AuthContext, expiry: Date, startedAt: Date)
        case deploymentProvisioning(AuditEvent.Context)
    }

    fileprivate let authority: Authority

    /// The authority of the database operator's provisioning command, which applies the deployment's inference
    /// configuration with the schema owner's login. It exists only in a process started as that command; any other
    /// process, such as a serving one, is refused.
    static func deploymentProvisioning(configuration: AuditConfiguration?, environment: Environment) throws -> Self {
        guard environment.commandInput.arguments.first == ProvisionInferenceCommand.name else { throw ServerError.forbidden }
        return .init(authority: .deploymentProvisioning(.inferenceProvisioning(configuration: configuration)))
    }

    func currentActor() throws -> AuditEvent.Context {
        try Task.checkCancellation()
        switch authority {
        case let .administrator(context, expiry, startedAt):
            let now = Date()
            guard expiry > now, (0...DelegationAuthority.freshness).contains(now.timeIntervalSince(startedAt)) else {
                throw ServerError.forbidden
            }
            return context.auditContext
        case let .deploymentProvisioning(context):
            return context
        }
    }
}


/// Platform administration of teams and inference: the configured realm role in an interactive, undelegated and
/// unexpired token of the researcher realm, confirmed by a live read of the account and its realm roles.
extension AuthorizationService {
    /// Authorizes a read of platform settings using the deployment's configured realm role.
    func authorizePlatformAdministration(role: String?) async throws -> AuditEvent.Context {
        try await preparePlatformAdministration(role: role).currentActor()
    }

    func preparePlatformAdministration(role: String?) async throws -> PlatformAdministrationAccess {
        try await preparePlatformAdministration(role: role, context: AuthContext.requireCurrent())
    }

    /// Refreshes the live role from the verified identity captured before entering Fluent.
    /// The provisioning authority has no account to read and stays as it is.
    func refreshPlatformAdministration(_ access: PlatformAdministrationAccess, role: String?) async throws -> PlatformAdministrationAccess {
        switch access.authority {
        case let .administrator(context, _, _):
            try await preparePlatformAdministration(role: role, context: context)
        case .deploymentProvisioning:
            access
        }
    }

    func preparePlatformAdministration(role: String?, context: AuthContext) async throws -> PlatformAdministrationAccess {
        let startedAt = Date()
        guard context.isResearcher, context.delegationID == nil,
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
        let access = PlatformAdministrationAccess(authority: .administrator(context: context, expiry: expiry, startedAt: startedAt))
        _ = try access.currentActor()
        return access
    }
}
