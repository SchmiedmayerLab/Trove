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
            // The raise in Lab is also a role change of Jane's membership, with the inviting administrator as initiator.
            let membership = try await TeamFixtures.membership(of: "jane", in: lab, on: app.db)
            let changes = try await TeamFixtures.auditRows(on: app.db).filter { $0.action == "team.member.role.changed" }
            #expect(changes == [.init(action: "team.member.role.changed", actor: "jane", group: lab, target: membership, version: "admin")])
        }
    }

    @Test
    func accountNamesComeFromTheConfiguredClaim() async throws {
        let accounts = try TeamInvitationSettings(identityClaim: "preferred_username", allowedDomains: ["stanford.edu"])
        try await TeamFixtures.withApp(teamInvitations: accounts) { app in
            let administrator = try await TeamFixtures.token("administrator", groups: ["/Lab/admin"])
            let team = try await GroupFixtures.createGroup(on: app.db, name: "Lab").requireId()
            _ = try await Self.invite("jdoe", role: .researcher, to: team, by: administrator, app: app)
            // A verified email address does not match where invitations name account names, such as Stanford SUNet IDs.
            let byEmail = try await TeamFixtures.token("jdoe-email", email: "jdoe@stanford.edu", person: Self.verified)
            #expect(try await Self.accept(token: byEmail, app: app).accepted.isEmpty)
            let jdoe = try await TeamFixtures.token("jdoe", email: "jdoe@stanford.edu", person: .init(claims: ["preferred_username": "JDoe"]))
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
            // A second pending invitation for the identity, as one created before the person was recorded.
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

    @Test
    func noOneJoinsByTheirOwnInvitationOrByAnInvitationFromBeforeTheirRemoval() async throws {
        try await TeamFixtures.withApp(teamInvitations: TeamInvitationTests.emailDomains) { app in
            let administrator = try await TeamFixtures.token("administrator", groups: ["/Lab/admin"])
            try await TeamFixtures.assign(["/Lab/researcher"], to: "jane")
            let team = try await GroupFixtures.createGroup(on: app.db, name: "Lab").requireId()
            // A platform administrator does not invite their own identity.
            let platform = try await TeamFixtures.token(
                TeamFixtures.platformAdministrator, email: "platform@example.com", person: Self.verified, roles: [TeamFixtures.platformAdminRole]
            )
            #expect(try await TeamInvitationTests.invite("platform@example.com", to: team, token: platform, app: app).status == .forbidden)
            // Jane has not been recorded, so the removal finds no invitation for her identity.
            let early = try await Self.invite("jane@example.com", role: .admin, to: team, by: administrator, app: app)
            let membership = try await TeamFixtures.membership(of: "jane", in: team, on: app.db)
            #expect(try await TeamMemberTests.remove(membership, from: team, token: administrator, app: app).status == .ok)
            let jane = try await TeamFixtures.token("jane", email: "jane@example.com", person: Self.verified)
            #expect(try await Self.accept(token: jane, app: app).accepted.isEmpty)
            #expect(try await Self.groups(token: jane, app: app).isEmpty)
            // A new invitation after the removal admits her again.
            #expect(try await TeamInvitationTests.revoke(early, in: team, token: administrator, app: app).status == .ok)
            let again = try await Self.invite("jane@example.com", role: .researcher, to: team, by: administrator, app: app)
            #expect(try await Self.accept(token: jane, app: app).accepted.map(\.invitationId) == [again])
            // An invitation that the invited person created grants nothing.
            let sql = try #require(app.db as? any SQLDatabase)
            try await sql.raw("""
                INSERT INTO team_invitations (id, group_id, identity_kind, identity, role, created_by_issuer, created_by_subject,
                    created_at, expires_at)
                VALUES (\(bind: UUID()), \(bind: team), 'email', 'platform@example.com', 'admin', \(bind: TestApp.researcherIssuer),
                    \(bind: TeamFixtures.platformAdministrator), \(bind: Date().addingTimeInterval(-60)), \(bind: Date().addingTimeInterval(3_600)))
                """)
                .run()
            #expect(try await Self.accept(token: platform, app: app).accepted.isEmpty)
            #expect(try await Self.groups(token: platform, app: app).isEmpty)
        }
    }

    @Test
    func onlyVerifiedAddressesAndNamesWithoutHiddenCharactersAreRecorded() async throws {
        let accounts = try TeamInvitationSettings(identityClaim: "trove_identity", allowedDomains: ["stanford.edu"])
        try await TeamFixtures.withApp(teamInvitations: accounts) { app in
            // A name in Persian keeps its zero-width non-joiner; a direction override or a control character drops the name.
            // `GroupService.isRecordableName` is checked for the other characters below.
            let persian = "\u{0633}\u{0627}\u{0631}\u{0627} \u{0645}\u{062D}\u{0645}\u{062F}\u{06CC}\u{200C}\u{0646}\u{0698}\u{0627}\u{062F}"
            let names = ["jdoe": "J\u{0000}Doe", "mallory": "Jane \u{202E}eoD", "sara": persian]
            for (subject, name) in names {
                let person = TestApp.TokenPerson(claims: ["trove_identity": subject], emailVerified: false, name: name)
                let token = try await TeamFixtures.token(subject, email: "\(subject)@stanford.edu", person: person)
                #expect(try await Self.accept(token: token, app: app).identity == subject)
            }
            let sql = try #require(app.db as? any SQLDatabase)
            let rows = try await sql.raw("SELECT subject, email, display_name FROM researcher_identities").all()
            let recorded = Dictionary(uniqueKeysWithValues: try rows.map {
                (try $0.decode(column: "subject", as: String.self), try $0.decode(column: "display_name", as: String?.self))
            })
            #expect(recorded["jdoe"] == .some(nil) && recorded["mallory"] == .some(nil))
            #expect(recorded["sara"] == .some(names["sara"]))
            #expect(try rows.allSatisfy { try $0.decode(column: "email", as: String?.self) == nil })
        }
    }

    @Test
    func aDisabledAccountAcceptsNothingAndAnExpiredInvitationStaysExpired() async throws {
        try await TeamFixtures.withApp(teamInvitations: TeamInvitationTests.emailDomains) { app in
            let administrator = try await TeamFixtures.token("administrator", groups: ["/Lab/admin"])
            let team = try await GroupFixtures.createGroup(on: app.db, name: "Lab").requireId()
            _ = try await Self.invite("disabled@example.com", role: .researcher, to: team, by: administrator, app: app)
            let disabled = try await TeamFixtures.token(TeamFixtures.disabledAccount, email: "disabled@example.com", person: Self.verified)
            let refused = try await app.sendRequest(.POST, "\(apiBasePath)/team-invitations/accept") { $0.bearerAuth(disabled) }
            #expect(refused.status == .forbidden)
            let account = AuditActor(issuer: TestApp.researcherIssuer, subject: TeamFixtures.disabledAccount)
            #expect(try await TeamAuthority.isMember(account, on: app.db) == false)
            let expired = try await TeamFixtures.invite(
                "inviter", identity: "late@example.com", to: team, on: app.db, expiresAt: Date().addingTimeInterval(-60)
            )
            let response = try await TeamInvitationTests.revoke(expired.uuidString, in: team, token: administrator, app: app)
            let invitation = try response.content.decode(Components.Schemas.TeamInvitation.self)
            #expect(invitation.state == .expired && invitation.revokedAt == nil)
            #expect(try await TeamFixtures.auditRows(on: app.db).map(\.action) == ["team.invitation.created"])
        }
    }

    @Test(arguments: ["Ra\u{200D}m", "\u{200F}Dana", "A\u{061C}B", "\u{200E}Dana", "\u{182A}\u{180E}\u{1820}"])
    func namesKeepTheirJoinersAndDirectionMarks(name: String) {
        #expect(GroupService.isRecordableName(name))
    }

    @Test(arguments: [
        "Jane\u{2066}X", "Ja\u{200B}ne", "\u{FEFF}Jane", "Ja\u{2060}ne", "Jane\u{2028}Doe", "Jane\u{00AD}", "Jane\u{E0041}",
        "Jane\u{E000}"
    ] + [0xFDD0, 0x10FFFF].compactMap { Unicode.Scalar($0).map { "Jane" + String($0) } })
    func namesWithHiddenCharactersAreNotRecorded(name: String) {
        #expect(!GroupService.isRecordableName(name))
    }
}
