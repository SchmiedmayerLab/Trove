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


/// Administrators of a team and platform administrators invite identities with a team role and revoke invitations.
struct TeamInvitationTests {
    static let emailDomains = try? TeamInvitationSettings(allowedDomains: ["example.com"])

    static func researcher(_ subject: String) -> AuditActor {
        .init(issuer: TestApp.researcherIssuer, subject: subject)
    }

    static func invite(
        _ identity: String,
        to team: UUID,
        token: String,
        app: Application,
        role: Components.Schemas.TeamRole = .researcher,
        expiresAt: Date? = nil
    ) async throws -> TestingHTTPResponse {
        let input = Components.Schemas.TeamInvitationInput(identity: identity, role: role, expiresAt: expiresAt)
        return try await AuthRouteRequest(.POST, "\(apiBasePath)/groups/\(team)/invitations", body: input).send(on: app, token: token)
    }

    static func invitations(_ team: UUID, token: String, app: Application, query: String = "") async throws -> TestingHTTPResponse {
        try await app.sendRequest(.GET, "\(apiBasePath)/groups/\(team)/invitations\(query)") { $0.bearerAuth(token) }
    }

    static func revoke(_ invitation: String, in team: UUID, token: String, app: Application) async throws -> TestingHTTPResponse {
        try await app.sendRequest(.POST, "\(apiBasePath)/groups/\(team)/invitations/\(invitation)/revoke") { $0.bearerAuth(token) }
    }

    @Test
    func administratorsInviteListAndRevoke() async throws {
        try await TeamFixtures.withApp(teamInvitations: Self.emailDomains) { app in
            let token = try await TeamFixtures.token("administrator", groups: ["/Lab/admin"])
            let team = try await GroupFixtures.createGroup(on: app.db, name: "Lab").requireId()
            let created = try await Self.invite(" Jane@Example.com ", to: team, token: token, app: app, role: .admin)
            #expect(created.status == .created)
            let invitation = try created.content.decode(Components.Schemas.TeamInvitation.self)
            #expect(invitation.identity == "jane@example.com" && invitation.identityKind == .email)
            #expect(invitation.role == .admin && invitation.state == .pending)
            let lifetime = invitation.expiresAt.timeIntervalSince(invitation.createdAt)
            #expect(abs(lifetime - 14 * 86_400) < 120)
            // A second pending invitation for the identity is refused.
            #expect(try await Self.invite("jane@example.com", to: team, token: token, app: app).status == .conflict)
            let pending = try await Self.invitations(team, token: token, app: app).content.decode(Components.Schemas.TeamInvitationPage.self)
            #expect(pending.items.map(\.id) == [invitation.id])

            let revoked = try await Self.revoke(invitation.id, in: team, token: token, app: app)
            #expect(revoked.status == .ok)
            let revokedAt = try #require(try revoked.content.decode(Components.Schemas.TeamInvitation.self).revokedAt)
            let retry = try await Self.revoke(invitation.id, in: team, token: token, app: app)
            #expect(try retry.content.decode(Components.Schemas.TeamInvitation.self).revokedAt == revokedAt)
            #expect(try await Self.invitations(team, token: token, app: app).content.decode(Components.Schemas.TeamInvitationPage.self).items.isEmpty)
            let all = try await Self.invitations(team, token: token, app: app, query: "?state=all").content
                .decode(Components.Schemas.TeamInvitationPage.self)
            #expect(all.items.map(\.state) == [.revoked])
            // An expired invitation is not pending, and the full list reports it as expired.
            let past = Date().addingTimeInterval(-60)
            let expired = try await TeamFixtures.invite("inviter", identity: "late@example.com", to: team, on: app.db, expiresAt: past)
            let listed = try await Self.invitations(team, token: token, app: app).content.decode(Components.Schemas.TeamInvitationPage.self)
            #expect(!listed.items.contains { $0.id.lowercased() == expired.uuidString.lowercased() })
            let everything = try await Self.invitations(team, token: token, app: app, query: "?state=all").content
                .decode(Components.Schemas.TeamInvitationPage.self)
            #expect(everything.items.first { $0.id.lowercased() == expired.uuidString.lowercased() }?.state == .expired)
            // After the revocation the identity can be invited again.
            #expect(try await Self.invite("jane@example.com", to: team, token: token, app: app).status == .created)
            #expect(try await TeamFixtures.auditRows(on: app.db).map(\.action) == [
                "team.invitation.created", "team.invitation.revoked", "team.invitation.created"
            ])
            #expect(try await TeamFixtures.auditRows(on: app.db).first?.version == "admin")
            #expect(try await Self.revoke(UUID().uuidString, in: team, token: token, app: app).status == .notFound)
        }
    }

    @Test(arguments: [
        "j\u{00E4}ne@example.com", "jane@other.org", "jane", "@example.com", "a@b@example.com", "jane @example.com",
        String(repeating: "j", count: 65) + "@example.com"
    ])
    func invalidEmailIdentitiesAreRefused(identity: String) async throws {
        try await TeamFixtures.withApp(teamInvitations: Self.emailDomains) { app in
            let token = try await TeamFixtures.token("administrator", groups: ["/Lab/admin"])
            let team = try await GroupFixtures.createGroup(on: app.db, name: "Lab").requireId()
            #expect(try await Self.invite(identity, to: team, token: token, app: app).status == .badRequest)
            #expect(try await TeamFixtures.auditRows(on: app.db).isEmpty)
        }
    }

    @Test
    func expiryIsBoundedAndAccountNamesFollowTheDomainRule() async throws {
        let accounts = try TeamInvitationSettings(identityClaim: "trove_identity", allowedDomains: ["stanford.edu"])
        try await TeamFixtures.withApp(teamInvitations: accounts) { app in
            let token = try await TeamFixtures.token("administrator", groups: ["/Lab/admin"])
            let team = try await GroupFixtures.createGroup(on: app.db, name: "Lab").requireId()
            let soon = Date().addingTimeInterval(3_600)
            let created = try await Self.invite("JDoe", to: team, token: token, app: app, expiresAt: soon)
            #expect(created.status == .created)
            let invitation = try created.content.decode(Components.Schemas.TeamInvitation.self)
            #expect(invitation.identity == "jdoe" && invitation.identityKind == .account)
            for late in [Date().addingTimeInterval(31 * 86_400), Date().addingTimeInterval(-60)] {
                #expect(try await Self.invite("other", to: team, token: token, app: app, expiresAt: late).status == .badRequest)
            }
            for value in ["j doe", "jdoe@other.org", ""] {
                #expect(try await Self.invite(value, to: team, token: token, app: app).status == .badRequest)
            }
            #expect(try await Self.invite("jdoe@stanford.edu", to: team, token: token, app: app).status == .created)
        }
    }

    @Test
    func withoutAllowedDomainsOnlyPeopleWhoSignedInMayBeInvitedByAddress() async throws {
        try await TeamFixtures.withApp { app in
            let token = try await TeamFixtures.token("administrator", groups: ["/Lab/admin"])
            let team = try await GroupFixtures.createGroup(on: app.db, name: "Lab").requireId()
            #expect(try await Self.invite("jane@example.com", to: team, token: token, app: app).status == .badRequest)
            let person = ResearcherIdentityRepository.Person(displayName: "Jane Doe", identity: "jane@example.com", email: "jane@example.com")
            try await ResearcherIdentityRepository.record(Self.researcher("jane"), as: person, kind: .email, on: app.db)
            #expect(try await Self.invite("jane@example.com", to: team, token: token, app: app).status == .created)
        }
    }

    @Test
    func onlyAdministratorsOfTheTeamAndPlatformAdministratorsInvite() async throws {
        try await TeamFixtures.withApp(teamInvitations: Self.emailDomains) { app in
            let tokens = [
                try await TeamFixtures.token("member", groups: ["/Lab/researcher"]),
                try await TeamFixtures.token("other-administrator", groups: ["/Other/admin"]),
                try await TeamFixtures.token("stranger")
            ]
            let team = try await GroupFixtures.createGroup(on: app.db, name: "Lab").requireId()
            try await GroupFixtures.createGroup(on: app.db, name: "Other")
            for token in tokens {
                #expect(try await Self.invite("jane@example.com", to: team, token: token, app: app).status == .forbidden)
                #expect(try await Self.invitations(team, token: token, app: app).status == .forbidden)
                // Paging is checked after the authorization.
                #expect(try await Self.invitations(team, token: token, app: app, query: "?limit=0").status == .forbidden)
            }
            #expect(try await TeamFixtures.auditRows(on: app.db).isEmpty)
            let platform = try await TeamFixtures.platformToken()
            #expect(try await Self.invite("jane@example.com", to: team, token: platform, app: app).status == .created)
            #expect(try await Self.invitations(team, token: platform, app: app, query: "?before=\(UUID())").status == .badRequest)
        }
    }

    @Test
    func aMemberIsNotInvitedAgainToTheirTeam() async throws {
        try await TeamFixtures.withApp(teamInvitations: Self.emailDomains) { app in
            let token = try await TeamFixtures.token("administrator", groups: ["/Lab/admin"])
            try await TeamFixtures.assign(["/Lab/researcher"], to: "jane")
            let team = try await GroupFixtures.createGroup(on: app.db, name: "Lab").requireId()
            let person = ResearcherIdentityRepository.Person(displayName: nil, identity: "jane@example.com", email: nil)
            try await ResearcherIdentityRepository.record(Self.researcher("jane"), as: person, kind: .email, on: app.db)
            #expect(try await Self.invite("jane@example.com", to: team, token: token, app: app).status == .conflict)
        }
    }

    @Test
    func candidatesCompleteThePeopleWhoSignedInForInvitersOnly() async throws {
        try await TeamFixtures.withApp(teamInvitations: Self.emailDomains) { app in
            let token = try await TeamFixtures.token("administrator", groups: ["/Lab/admin"])
            let member = try await TeamFixtures.token("member", groups: ["/Lab/researcher"])
            let team = try await GroupFixtures.createGroup(on: app.db, name: "Lab").requireId()
            for (subject, name) in [("jane", "Jane Doe"), ("jan", "Jan Roe"), ("percent", "100% Sure")] {
                let person = ResearcherIdentityRepository.Person(displayName: name, identity: "\(subject)@example.com", email: "\(subject)@example.com")
                try await ResearcherIdentityRepository.record(Self.researcher(subject), as: person, kind: .email, on: app.db)
            }
            func search(_ query: String, as token: String) async throws -> TestingHTTPResponse {
                let encoded = query.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? query
                return try await app.sendRequest(.GET, "\(apiBasePath)/groups/\(team)/invitation-candidates?query=\(encoded)") { $0.bearerAuth(token) }
            }
            let found = try await search("JAN", as: token).content.decode(Components.Schemas.TeamInvitationCandidates.self)
            #expect(Set(found.people.compactMap(\.identity)) == ["jane@example.com", "jan@example.com"])
            let byName = try await search("roe", as: token).content.decode(Components.Schemas.TeamInvitationCandidates.self)
            #expect(byName.people.compactMap(\.displayName) == ["Jan Roe"])
            // Wildcards match only themselves.
            let wildcard = try await search("0%", as: token).content.decode(Components.Schemas.TeamInvitationCandidates.self)
            #expect(wildcard.people.compactMap(\.displayName) == ["100% Sure"])
            #expect(try await search("j", as: token).status == .badRequest)
            #expect(try await search("jan", as: member).status == .forbidden)
            #expect(try await search("j", as: member).status == .forbidden)
        }
    }

    @Test
    func thePolicyNamesTheIdentityKindForResearchers() async throws {
        try await TeamFixtures.withApp(teamInvitations: Self.emailDomains) { app in
            let researcher = try await TeamFixtures.token("stranger")
            let response = try await app.sendRequest(.GET, "\(apiBasePath)/team-invitations/policy") { $0.bearerAuth(researcher) }
            let policy = try response.content.decode(Components.Schemas.TeamInvitationPolicy.self)
            #expect(policy.identityKind == .email && policy.allowedDomains == ["example.com"])
        }
    }

    @Test
    func identitiesArePurgedAfterTheirRetention() async throws {
        try await TeamFixtures.withApp { app in
            for (subject, days) in [("former", 366.0), ("recent", 364.0)] {
                let person = ResearcherIdentityRepository.Person(displayName: nil, identity: "\(subject)@example.com", email: nil)
                try await ResearcherIdentityRepository.record(Self.researcher(subject), as: person, kind: .email, on: app.db)
                let sql = try #require(app.db as? any SQLDatabase)
                let then = Date().addingTimeInterval(-days * 86_400)
                try await sql.raw("""
                    UPDATE researcher_identities SET first_seen_at = \(bind: then), last_seen_at = \(bind: then) WHERE subject = \(bind: subject)
                    """)
                    .run()
            }
            try await ResearcherIdentityRepository.purge(on: app.db)
            #expect(try await ResearcherIdentityRepository.isKnown("former@example.com", kind: .email, on: app.db) == false)
            #expect(try await ResearcherIdentityRepository.isKnown("recent@example.com", kind: .email, on: app.db))
        }
    }
}
