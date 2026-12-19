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

    /// A study access audit event as stored.
    struct StudyAuditRow: Equatable, Sendable {
        let action: String
        let actor: String
        let study: UUID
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
        teamInvitations: TeamInvitationSettings? = nil,
        directory: DirectoryService? = nil,
        repeatableReadDefault: Bool = false,
        _ body: @escaping @Sendable (Application) async throws -> Void
    ) async throws {
        try await TestApp.withApp(
            token: .none,
            grantorAuthority: liveAccounts,
            platformAdministration: platformAdministration,
            teamInvitations: teamInvitations,
            directory: directory,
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
        try await token(subject, email: "test@example.com", person: .init(), roles: roles, groups: groups, expiration: expiration)
    }

    /// A token of `subject` with an email address and claims about the person, as team invitations read them.
    static func token(
        _ subject: String,
        email: String,
        person: TestApp.TokenPerson,
        roles: [String] = [],
        groups: [String] = [],
        expiration: Date = Date().addingTimeInterval(3600)
    ) async throws -> String {
        let keys = JWTKeyCollection()
        await keys.add(hmac: HMACKey(from: TestApp.testSecret), digestAlgorithm: .sha256, kid: "test-key")
        return try await TestApp.signToken(
            keys: keys, subject: subject, email: email, roles: roles, groups: groups, expiration: expiration, person: person
        )
    }

    /// The keys that sign the tokens of the test applications.
    static func keys() async -> JWTKeyCollection {
        let keys = JWTKeyCollection()
        await keys.add(hmac: HMACKey(from: TestApp.testSecret), digestAlgorithm: .sha256, kid: "test-key")
        return keys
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

    /// The ID of the subject's active membership in the team.
    static func membership(of subject: String, in group: UUID, on database: any Database) async throws -> UUID {
        guard let sql = database as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
        guard let row = try await sql.raw("""
            SELECT id FROM team_memberships
            WHERE group_id = \(bind: group) AND member_issuer = \(bind: TestApp.researcherIssuer) AND member_subject = \(bind: subject)
                AND removed_at IS NULL
            """)
            .first() else {
            throw ServerError.notFound(resource: "Team member", identifier: subject)
        }
        return try row.decode(column: "id", as: UUID.self)
    }

    /// Records the subject's identity as a sign-in would, and invites that identity and `other` to the team.
    /// Returns the ID of the invitation for the subject.
    @discardableResult
    static func invite(
        _ subject: String, identity: String, to group: UUID, on database: any Database, expiresAt: Date = Date().addingTimeInterval(86_400)
    ) async throws -> UUID {
        guard let sql = database as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
        let now = Date()
        let created = min(now, expiresAt.addingTimeInterval(-86_400))
        // An email address where the value has `@`, as with a deployment without an identity provider.
        let kind = identity.contains("@") ? "email" : "account"
        try await sql.raw("""
            INSERT INTO researcher_identities (issuer, subject, identity_kind, identity, first_seen_at, last_seen_at)
            VALUES (\(bind: TestApp.researcherIssuer), \(bind: subject), \(bind: kind), \(bind: identity), \(bind: now), \(bind: now))
            """)
            .run()
        var invitation = UUID()
        for invitee in [identity, "other-\(identity)"] {
            let id = UUID()
            if invitee == identity {
                invitation = id
            }
            try await sql.raw("""
                INSERT INTO team_invitations (id, group_id, identity_kind, identity, role, created_by_issuer, created_by_subject,
                    created_at, expires_at)
                VALUES (\(bind: id), \(bind: group), \(bind: kind), \(bind: invitee), 'admin', \(bind: TestApp.researcherIssuer), 'inviter',
                    \(bind: created), \(bind: expiresAt))
                """)
                .run()
        }
        return invitation
    }

    /// The study audit events, in the order they were written.
    static func studyAuditRows(on database: any Database) async throws -> [StudyAuditRow] {
        guard let sql = database as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
        return try await sql.raw("""
            SELECT action, actor_subject, study_id, target_id, target_version FROM audit_events
            WHERE action LIKE 'study.access.%' ORDER BY occurred_at, id
            """)
            .all()
            .map { row in
                StudyAuditRow(
                    action: try row.decode(column: "action", as: String.self),
                    actor: try row.decode(column: "actor_subject", as: String.self),
                    study: try row.decode(column: "study_id", as: UUID.self),
                    target: try row.decode(column: "target_id", as: UUID.self),
                    version: try row.decode(column: "target_version", as: String?.self)
                )
            }
    }

    /// A researcher context with a verified email address, as the authentication middleware builds it.
    static func verified(_ subject: String, email: String, name: String? = nil) -> AuthContext {
        .init(
            issuer: TestApp.researcherIssuer,
            subject: subject,
            email: email,
            roles: [],
            realm: .researcher,
            participantRole: TestApp.participantRole,
            executingClientID: "trove-web",
            tokenExpiresAt: Date().addingTimeInterval(3600),
            person: .init(emailVerified: true, displayName: name)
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
