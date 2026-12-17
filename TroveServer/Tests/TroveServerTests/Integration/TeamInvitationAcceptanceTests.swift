//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Fluent
import Foundation
import SQLKit
import Testing
import TroveAPIServer
@testable import TroveServer
import Vapor
import VaporTesting


/// The invited person accepts at sign-in: the identity claim matches, the membership is bound to the account, and the
/// person is recorded for member lists and the invitation form.
struct TeamInvitationAcceptanceTests {
    private static let verified = TestApp.TokenPerson(emailVerified: true, name: "Jane Doe")

    static func accept(token: String, app: Application) async throws -> Components.Schemas.TeamInvitationAcceptance {
        let response = try await app.sendRequest(.POST, "\(apiBasePath)/team-invitations/accept") { $0.bearerAuth(token) }
        try #require(response.status == .ok)
        return try response.content.decode(Components.Schemas.TeamInvitationAcceptance.self)
    }

    private static func groups(token: String, app: Application) async throws -> [Components.Schemas.GroupResponse] {
        try await app.sendRequest(.GET, "\(apiBasePath)/groups") { $0.bearerAuth(token) }.content.decode([Components.Schemas.GroupResponse].self)
    }

    private static func invite(
        _ identity: String, role: Components.Schemas.TeamRole, to team: UUID, by token: String, app: Application
    ) async throws -> String {
        let response = try await TeamInvitationTests.invite(identity, to: team, token: token, app: app, role: role)
        try #require(response.status == .created)
        return try response.content.decode(Components.Schemas.TeamInvitation.self).id
    }

    @Test
    func theInvitedPersonJoinsOnlyTheInvitingTeam() async throws {
        try await TeamFixtures.withApp(teamInvitations: TeamInvitationTests.emailDomains) { app in
            let administrator = try await TeamFixtures.token("administrator", groups: ["/Lab/admin"])
            let team = try await GroupFixtures.createGroup(on: app.db, name: "Lab").requireId()
            let other = try await GroupFixtures.createGroup(on: app.db, name: "Other").requireId()
            let invitation = try await Self.invite("jane@example.com", role: .researcher, to: team, by: administrator, app: app)
            let jane = try await TeamFixtures.token("jane", email: "Jane@Example.com", person: Self.verified)

            let acceptance = try await Self.accept(token: jane, app: app)
            #expect(acceptance.identity == "jane@example.com" && acceptance.identityKind == .email)
            #expect(acceptance.accepted.map(\.invitationId) == [invitation])
            #expect(acceptance.accepted.map(\.role) == [.researcher])
            #expect(try await Self.groups(token: jane, app: app).map(\.id) == [team.uuidString])
            #expect(try await app.sendRequest(.GET, "\(apiBasePath)/groups/\(other)") { $0.bearerAuth(jane) }.status == .forbidden)
            // A second call accepts nothing more.
            #expect(try await Self.accept(token: jane, app: app).accepted.isEmpty)

            let events = try await TeamFixtures.auditRows(on: app.db)
            #expect(events.map(\.action) == ["team.invitation.created", "team.invitation.accepted"])
            let acceptedEvent = try #require(events.last)
            #expect(acceptedEvent.actor == "jane" && acceptedEvent.target.uuidString.lowercased() == invitation.lowercased())
            #expect(acceptedEvent.version == "researcher")
            let sql = try #require(app.db as? any SQLDatabase)
            let initiator = try await sql.raw("""
                SELECT initiator_subject FROM audit_events WHERE action = 'team.invitation.accepted'
                """)
                .first()?
                .decode(column: "initiator_subject", as: String?.self)
            #expect(initiator == "administrator")
            // The member list shows the person as recorded at the acceptance.
            let members = try await TeamMemberTests.members(team, token: administrator, app: app).content
                .decode(Components.Schemas.TeamMemberPage.self)
            let joined = try #require(members.members.first { $0.role == .researcher })
            #expect(joined.person.displayName == "Jane Doe" && joined.person.identity == "jane@example.com")
            #expect(joined.invitationId == invitation)
            let invitations = try await TeamInvitationTests.invitations(team, token: administrator, app: app, query: "?state=all").content
                .decode(Components.Schemas.TeamInvitationPage.self)
            #expect(invitations.items.map(\.state) == [.accepted])
            #expect(try await TeamInvitationTests.revoke(invitation, in: team, token: administrator, app: app).status == .conflict)
        }
    }

    @Test
    func unverifiedAddressesOtherIdentitiesAndEndedInvitationsAcceptNothing() async throws {
        try await TeamFixtures.withApp(teamInvitations: TeamInvitationTests.emailDomains) { app in
            let administrator = try await TeamFixtures.token("administrator", groups: ["/Lab/admin"])
            let team = try await GroupFixtures.createGroup(on: app.db, name: "Lab").requireId()
            _ = try await Self.invite("jane@example.com", role: .researcher, to: team, by: administrator, app: app)
            let revoked = try await Self.invite("joe@example.com", role: .researcher, to: team, by: administrator, app: app)
            #expect(try await TeamInvitationTests.revoke(revoked, in: team, token: administrator, app: app).status == .ok)
            let unverified = try await TeamFixtures.token("jane", email: "jane@example.com", person: .init(emailVerified: false))
            let noIdentity = try await Self.accept(token: unverified, app: app)
            #expect(noIdentity.identity == nil && noIdentity.accepted.isEmpty)
            let joe = try await TeamFixtures.token("joe", email: "joe@example.com", person: Self.verified)
            #expect(try await Self.accept(token: joe, app: app).accepted.isEmpty)
            let somebody = try await TeamFixtures.token("somebody", email: "somebody@example.com", person: Self.verified)
            #expect(try await Self.accept(token: somebody, app: app).accepted.isEmpty)
            // A participant realm token is not a researcher.
            let participant = try await TestApp.signToken(
                keys: TeamFixtures.keys(),
                realm: .participant,
                subject: "jane",
                email: "jane@example.com",
                roles: [TestApp.participantRole],
                clientID: "trove-app",
                person: Self.verified
            )
            let response = try await app.sendRequest(.POST, "\(apiBasePath)/team-invitations/accept") { $0.bearerAuth(participant) }
            #expect(response.status == .forbidden)
            #expect(try await TeamAuthority.isMember(.init(issuer: TestApp.researcherIssuer, subject: "jane"), on: app.db) == false)
        }
    }

    @Test
    func anExpiredInvitationGrantsNothing() async throws {
        try await TeamFixtures.withApp(teamInvitations: TeamInvitationTests.emailDomains) { app in
            let team = try await GroupFixtures.createGroup(on: app.db, name: "Lab").requireId()
            let expired = try await TeamFixtures.invite(
                "inviter", identity: "jane@example.com", to: team, on: app.db, expiresAt: Date().addingTimeInterval(-60)
            )
            let jane = try await TeamFixtures.token("jane", email: "jane@example.com", person: Self.verified)
            #expect(try await Self.accept(token: jane, app: app).accepted.isEmpty)
            let sql = try #require(app.db as? any SQLDatabase)
            let row = try await sql.raw("SELECT accepted_at FROM team_invitations WHERE id = \(bind: expired)").first()
            #expect(try row?.decode(column: "accepted_at", as: Date?.self) == nil)
        }
    }

    @Test
    func anAcceptanceRaisesARoleAndNeverLowersOne() async throws {
        try await TeamFixtures.withApp(teamInvitations: TeamInvitationTests.emailDomains) { app in
            let administrator = try await TeamFixtures.token("administrator", groups: ["/Lab/admin", "/Core/admin"])
            try await TeamFixtures.assign(["/Lab/researcher", "/Core/admin"], to: "jane")
            let lab = try await GroupFixtures.createGroup(on: app.db, name: "Lab").requireId()
            let core = try await GroupFixtures.createGroup(on: app.db, name: "Core").requireId()
            _ = try await Self.invite("jane@example.com", role: .admin, to: lab, by: administrator, app: app)
            _ = try await Self.invite("jane@example.com", role: .researcher, to: core, by: administrator, app: app)
            let jane = try await TeamFixtures.token("jane", email: "jane@example.com", person: Self.verified)
            let accepted = try await Self.accept(token: jane, app: app).accepted
            #expect(Set(accepted.map { "\($0.groupId):\($0.role.rawValue)" }) == ["\(lab):admin", "\(core):admin"])
            let roles = Dictionary(uniqueKeysWithValues: try await Self.groups(token: jane, app: app).map { ($0.id, $0.role) })
            #expect(roles == [lab.uuidString: .admin, core.uuidString: .admin])
        }
    }

    @Test
    func accountNamesComeFromTheConfiguredClaim() async throws {
        let accounts = try TeamInvitationSettings(identityClaim: "trove_identity", allowedDomains: ["stanford.edu"])
        try await TeamFixtures.withApp(teamInvitations: accounts) { app in
            let administrator = try await TeamFixtures.token("administrator", groups: ["/Lab/admin"])
            let team = try await GroupFixtures.createGroup(on: app.db, name: "Lab").requireId()
            _ = try await Self.invite("jdoe", role: .researcher, to: team, by: administrator, app: app)
            // A verified email address does not match where invitations name account names.
            let byEmail = try await TeamFixtures.token("jdoe-email", email: "jdoe@stanford.edu", person: Self.verified)
            #expect(try await Self.accept(token: byEmail, app: app).accepted.isEmpty)
            let jdoe = try await TeamFixtures.token("jdoe", email: "jdoe@stanford.edu", person: .init(claims: ["trove_identity": "JDoe"]))
            let acceptance = try await Self.accept(token: jdoe, app: app)
            #expect(acceptance.identityKind == .account && acceptance.identity == "jdoe")
            #expect(acceptance.accepted.count == 1)
        }
    }

    @Test
    func aRemovalRevokesTheInvitationsOfTheRecordedIdentity() async throws {
        try await TeamFixtures.withApp(teamInvitations: TeamInvitationTests.emailDomains) { app in
            let administrator = try await TeamFixtures.token("administrator", groups: ["/Lab/admin"])
            let team = try await GroupFixtures.createGroup(on: app.db, name: "Lab").requireId()
            _ = try await Self.invite("jane@example.com", role: .researcher, to: team, by: administrator, app: app)
            let jane = try await TeamFixtures.token("jane", email: "jane@example.com", person: Self.verified)
            #expect(try await Self.accept(token: jane, app: app).accepted.count == 1)
            // An invitation created while the person was not yet recorded stays pending after the acceptance.
            let pending = try await TeamFixtures.invite("earlier", identity: "jane@example.com", to: team, on: app.db).uuidString
            let membership = try await TeamFixtures.membership(of: "jane", in: team, on: app.db)
            #expect(try await TeamMemberTests.remove(membership, from: team, token: administrator, app: app).status == .ok)
            #expect(try await Self.accept(token: jane, app: app).accepted.isEmpty)
            #expect(try await Self.groups(token: jane, app: app).isEmpty)
            let all = try await TeamInvitationTests.invitations(team, token: administrator, app: app, query: "?state=all").content
                .decode(Components.Schemas.TeamInvitationPage.self)
            #expect(all.items.first { $0.id.lowercased() == pending.lowercased() }?.state == .revoked)
        }
    }
}
