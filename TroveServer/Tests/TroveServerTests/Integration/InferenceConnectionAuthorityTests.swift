// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import Grove
import Synchronization
import Testing
@testable import TroveServer


/// Inference connections are authorized by the team role that Trove stores, read on the transaction of the
/// effect, and by an enabled identity service account.
struct InferenceConnectionAuthorityTests {
    private static let subject = "investigator"

    @Test(arguments: [
        (InferenceConnectionAccess.Permission.readMetadata, AuthContext.GroupRole?.some(.researcher), true),
        (.readMetadata, nil, false),
        (.manageCredentials, .researcher, false),
        (.manageCredentials, .admin, true),
        (.checkConnection, .researcher, false),
        (.checkConnection, .admin, true),
        // A team administrator approves a connection's policy; a researcher approves it only with an editing grant.
        (.approvePolicy, .researcher, false),
        (.approvePolicy, .admin, true)
    ])
    func permissionsFollowTheStoredTeamRole(permission: InferenceConnectionAccess.Permission, role: AuthContext.GroupRole?, allowed: Bool)
        async throws {
        try await TestApp.withApp { app, _ in
            let team = try await GroupFixtures.createGroup(on: app.db, name: "Inference").requireId()
            if let role {
                try await TeamFixtures.grant(["/Inference/\(role.rawValue)"], on: app.db, to: Self.subject)
            }
            let service = Self.service()
            let access = try await Self.prepare(service, actor: Self.actor(), permission: permission, teamID: team)
            if allowed {
                let audit = try await Self.authorize(service, access: access, permission: permission, teamID: team, database: app.db)
                #expect(audit.actor == Self.actor().auditContext.actor)
            } else {
                await #expect {
                    try await Self.authorize(service, access: access, permission: permission, teamID: team, database: app.db)
                } throws: { ($0 as? ServerError)?.status == .forbidden }
            }
        }
    }

    /// The study-editor or principal-investigator grant on a study of the team also approves a connection's policy. It
    /// grants no other connection permission, and a grant on a study of another team grants nothing here.
    @Test(arguments: [
        (["/Inference/researcher", "/Inference/data-reader"], false),
        (["/Inference/researcher", "/Inference/data-exporter", "/Inference/audit-reader"], false),
        (["/Inference/researcher", "/Inference/study-editor"], true),
        (["/Inference/researcher", "/Inference/principal-investigator"], true),
        (["/Inference/researcher", "/Other/researcher", "/Other/study-editor"], false)
    ])
    func editingGrantsApproveConnectionPolicies(paths: [String], approves: Bool) async throws {
        try await TestApp.withApp { app, _ in
            let team = try await GroupFixtures.createGroup(on: app.db, name: "Inference").requireId()
            let other = try await GroupFixtures.createGroup(on: app.db, name: "Other").requireId()
            try await StudyFixtures.createStudy(on: app.db, groupId: team)
            try await StudyFixtures.createStudy(on: app.db, groupId: other)
            try await TeamFixtures.grant(paths, on: app.db, to: Self.subject)
            let service = Self.service()
            for permission in [InferenceConnectionAccess.Permission.approvePolicy, .manageCredentials, .checkConnection] {
                let access = try await Self.prepare(service, actor: Self.actor(), permission: permission, teamID: team)
                if approves && permission == .approvePolicy {
                    _ = try await Self.authorize(service, access: access, permission: permission, teamID: team, database: app.db)
                } else {
                    await #expect {
                        try await Self.authorize(service, access: access, permission: permission, teamID: team, database: app.db)
                    } throws: { ($0 as? ServerError)?.status == .forbidden }
                }
            }
        }
    }

    /// A demotion or removal that commits after access was prepared fences the effect.
    @Test(arguments: [false, true])
    func roleChangesAfterPreparationAreSeenByTheTransaction(removes: Bool) async throws {
        try await TestApp.withApp { app, _ in
            let team = try await GroupFixtures.createGroup(on: app.db, name: "Inference").requireId()
            try await TeamFixtures.grant(["/Inference/admin"], on: app.db, to: Self.subject)
            let service = Self.service()
            let access = try await Self.prepare(service, actor: Self.actor(), permission: .manageCredentials, teamID: team)
            if removes {
                try await TeamFixtures.removeMembership(from: team, on: app.db, of: Self.subject)
            } else {
                try await TeamFixtures.changeRole(in: team, to: .researcher, on: app.db, of: Self.subject)
            }
            await #expect {
                try await Self.authorize(service, access: access, permission: .manageCredentials, teamID: team, database: app.db)
            } throws: { ($0 as? ServerError)?.status == .forbidden }
        }
    }

    @Test(arguments: [
        (subject, TestApp.researcherIssuer, false),
        ("different-user", TestApp.researcherIssuer, true),
        (subject, "https://other.example/realms/trove-researchers", true),
        // Canonically equivalent identities are different accounts.
        ("investigato\u{0301}r", TestApp.researcherIssuer, true)
    ])
    func onlyTheEnabledAccountOfTheCallerIsAccepted(liveSubject: String, liveIssuer: String, enabled: Bool) async throws {
        try await TestApp.withApp { app, _ in
            let team = try await GroupFixtures.createGroup(on: app.db, name: "Inference").requireId()
            try await TeamFixtures.grant(["/Inference/admin"], on: app.db, to: Self.subject)
            let service = AuthorizationService(grantorAuthority: .init { _ in
                .init(issuer: liveIssuer, subject: liveSubject, enabled: enabled)
            })
            let access = try await Self.prepare(service, actor: Self.actor(), permission: .readMetadata, teamID: team)
            await #expect {
                try await Self.authorize(service, access: access, permission: .readMetadata, teamID: team, database: app.db)
            } throws: { ($0 as? ServerError)?.status == .forbidden }
        }
    }
}


extension InferenceConnectionAuthorityTests {
    @Test
    func delegationAndExpiredTokensCannotPrepareAccess() async throws {
        let teamID = UUID()
        let actors = [
            Self.actor(clientAccess: .delegatedDraft, delegationID: UUID()),
            Self.actor(delegationID: UUID()),
            Self.actor(expiresAt: .distantPast),
            Self.actor(expiresAt: nil),
            // An account without any team membership causes no read of the identity service.
            Self.actor(isTeamMember: false)
        ]
        let calls = Mutex(0)
        let service = AuthorizationService(grantorAuthority: .init { identity in
            calls.withLock { $0 += 1 }
            return .init(issuer: identity.issuer, subject: identity.subject, enabled: true)
        })
        for actor in actors {
            await #expect {
                try await Self.prepare(service, actor: actor, permission: .manageCredentials, teamID: teamID)
            } throws: { ($0 as? ServerError)?.status == .forbidden }
        }
        #expect(calls.withLock { $0 } == 0)
        _ = try await Self.prepare(service, actor: Self.actor(), permission: .manageCredentials, teamID: teamID)
        #expect(calls.withLock { $0 } == 1)
    }

    @Test
    func preparedAccessIsBoundToGroupPermissionAndTransaction() async throws {
        let actor = Self.actor()
        let service = Self.service()
        try await TestApp.withApp { app, _ in
            let groupID = try await GroupFixtures.createGroup(on: app.db, name: "Inference").requireId()
            let otherID = try await GroupFixtures.createGroup(on: app.db, name: "Other").requireId()
            try await TeamFixtures.grant(["/Inference/admin", "/Other/admin"], on: app.db, to: Self.subject)
            let access = try await Self.prepare(service, actor: actor, permission: .manageCredentials, teamID: groupID)
            let matched = try await Self.authorize(service, access: access, permission: .manageCredentials, teamID: groupID, database: app.db)
            #expect(matched.actor == actor.auditContext.actor)
            await #expect(throws: AuditError.transactionRequired) {
                try await service.authorizeInferenceConnection(access, permission: .manageCredentials, groupID: groupID, on: app.db)
            }
            let mismatches: [(InferenceConnectionAccess.Permission, UUID)] = [
                (.approvePolicy, groupID), (.manageCredentials, otherID), (.checkConnection, groupID)
            ]
            for (permission, target) in mismatches {
                let fresh = try await Self.prepare(service, actor: actor, permission: permission, teamID: target)
                let accepted = try await Self.authorize(service, access: fresh, permission: permission, teamID: target, database: app.db)
                #expect(accepted.actor == actor.auditContext.actor)
                await #expect {
                    try await Self.authorize(service, access: access, permission: permission, teamID: target, database: app.db)
                } throws: { ($0 as? ServerError)?.status == .forbidden }
            }
        }
    }

    @Test
    func preparedAccessCannotOutliveTheToken() async throws {
        let service = Self.service()
        try await TestApp.withApp { app, _ in
            let groupID = try await GroupFixtures.createGroup(on: app.db, name: "Inference").requireId()
            try await TeamFixtures.grant(["/Inference/admin"], on: app.db, to: Self.subject)
            let expiry = Date().addingTimeInterval(3)
            let actor = Self.actor(expiresAt: expiry)
            let access = try await Self.prepare(service, actor: actor, permission: .manageCredentials, teamID: groupID)
            let before = try await Self.authorize(service, access: access, permission: .manageCredentials, teamID: groupID, database: app.db)
            #expect(before.actor == actor.auditContext.actor)
            try await Task.sleep(for: .seconds(max(0, expiry.timeIntervalSinceNow) + 0.02))
            try #require(Date() >= expiry)
            await #expect {
                try await Self.authorize(service, access: access, permission: .manageCredentials, teamID: groupID, database: app.db)
            } throws: { ($0 as? ServerError)?.status == .forbidden }
            let renewed = try await Self.prepare(service, actor: Self.actor(), permission: .manageCredentials, teamID: groupID)
            let after = try await Self.authorize(service, access: renewed, permission: .manageCredentials, teamID: groupID, database: app.db)
            #expect(after.actor == actor.auditContext.actor)
        }
    }
}


extension InferenceConnectionAuthorityTests {
    private static func service() -> AuthorizationService {
        AuthorizationService(grantorAuthority: .init { identity in
            .init(issuer: identity.issuer, subject: identity.subject, enabled: true)
        })
    }

    private static func prepare(
        _ service: AuthorizationService, actor: AuthContext, permission: InferenceConnectionAccess.Permission, teamID: UUID
    ) async throws -> InferenceConnectionAccess {
        try await AuthContext.$current.withValue(actor) {
            try await service.prepareInferenceConnectionAccess(permission, groupID: teamID)
        }
    }

    private static func authorize(
        _ service: AuthorizationService,
        access: InferenceConnectionAccess,
        permission: InferenceConnectionAccess.Permission,
        teamID: UUID,
        database: any Database
    ) async throws -> AuditEvent.Context {
        try await database.transaction {
            try await service.authorizeInferenceConnection(access, permission: permission, groupID: teamID, on: $0)
        }
    }

    private static func actor(
        clientAccess: KeycloakClientPolicy.Access = .interactive,
        delegationID: UUID? = nil,
        expiresAt: Date? = .distantFuture,
        isTeamMember: Bool = true
    ) -> AuthContext {
        .init(
            issuer: TestApp.researcherIssuer,
            subject: subject,
            email: "",
            roles: [],
            realm: .researcher,
            participantRole: "participant",
            isTeamMember: isTeamMember,
            executingClientID: "inference-test",
            clientAccess: clientAccess,
            delegationID: delegationID,
            tokenExpiresAt: expiresAt
        )
    }
}
