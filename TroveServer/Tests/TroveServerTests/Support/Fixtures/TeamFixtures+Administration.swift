//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Fluent
import Foundation
import JWTKit
import SQLKit
@testable import TroveServer
import Vapor


/// Platform administrators, live account reads and audit rows for team administration tests.
extension TeamFixtures {
    /// A team audit event as stored.
    struct AuditRow: Equatable, Sendable {
        let action: String
        let actor: String
        let group: UUID
        let target: UUID
        let version: String?
    }

    static let platformAdminRole = "trove-platform-admin"
    /// The subject that the live read confirms as platform administrator.
    static let platformAdministrator = "platform-administrator"
    /// A subject whose account the live read reports as disabled.
    static let disabledAccount = "disabled-account"

    /// The live read of the identity service: every account exists and is enabled except `disabledAccount`, and only
    /// `platformAdministrator` and `disabledAccount` hold the platform administrator role.
    static let liveAccounts = GrantorAuthorityProvider { actor in
        let roles = [platformAdministrator, disabledAccount].contains(actor.subject) ? [platformAdminRole] : []
        return .init(issuer: actor.issuer, subject: actor.subject, enabled: actor.subject != disabledAccount, roles: roles)
    }

    static let platform = PlatformAdministrationStandIn(authority: liveAccounts, role: platformAdminRole)

    /// An application with the live account read and the platform administrator role.
    static func withApp(
        platformAdministration: PlatformAdministrationStandIn? = platform,
        repeatableReadDefault: Bool = false,
        _ body: @escaping @Sendable (Application) async throws -> Void
    ) async throws {
        try await TestApp.withApp(
            token: .none,
            grantorAuthority: liveAccounts,
            platformAdministration: platformAdministration,
            repeatableReadDefault: repeatableReadDefault,
            postgresConnectionsPerEventLoop: 2
        ) { app, _ in
            try await body(app)
        }
    }

    /// A token of `subject` for the dashboard. Its group paths become memberships and grants of the subject.
    static func token(
        _ subject: String, roles: [String] = [], groups: [String] = [], expiration: Date = Date().addingTimeInterval(3600)
    ) async throws -> String {
        let keys = JWTKeyCollection()
        await keys.add(hmac: HMACKey(from: TestApp.testSecret), digestAlgorithm: .sha256, kid: "test-key")
        return try await TestApp.signToken(keys: keys, subject: subject, roles: roles, groups: groups, expiration: expiration)
    }

    /// A token of the platform administrator.
    static func platformToken(_ subject: String = platformAdministrator) async throws -> String {
        try await token(subject, roles: [platformAdminRole])
    }

    /// A request context as the authentication middleware builds it for a researcher realm token.
    static func context(
        _ subject: String,
        roles: [String] = [],
        access: KeycloakClientPolicy.Access = .interactive,
        delegationID: UUID? = nil,
        expiry: Date? = Date().addingTimeInterval(3600)
    ) -> AuthContext {
        .init(
            issuer: TestApp.researcherIssuer,
            subject: subject,
            email: "",
            roles: roles,
            realm: .researcher,
            participantRole: TestApp.participantRole,
            executingClientID: "trove-web",
            clientAccess: access,
            delegationID: delegationID,
            tokenExpiresAt: expiry
        )
    }

    /// The team audit events, in the order they were written.
    static func auditRows(on database: any Database) async throws -> [AuditRow] {
        guard let sql = database as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
        return try await sql.raw("""
            SELECT action, actor_subject, group_id, target_id, target_version FROM audit_events
            WHERE action LIKE 'team.%' ORDER BY occurred_at, id
            """)
            .all()
            .map { row in
                AuditRow(
                    action: try row.decode(column: "action", as: String.self),
                    actor: try row.decode(column: "actor_subject", as: String.self),
                    group: try row.decode(column: "group_id", as: UUID.self),
                    target: try row.decode(column: "target_id", as: UUID.self),
                    version: try row.decode(column: "target_version", as: String?.self)
                )
            }
    }
}
