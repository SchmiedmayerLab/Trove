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


/// The invitation routes deny callers without authority before they change or read anything, and a change whose audit
/// event cannot be written changes nothing.
struct TeamInvitationRouteTests {
    static func authRequests(group: UUID = dummyUUID, invitation: UUID = dummyUUID) -> [AuthRouteRequest] {
        let team = "\(apiBasePath)/groups/\(group.uuidString)"
        return [
            .init(.GET, "\(team)/invitations"),
            .init(.POST, "\(team)/invitations", body: Components.Schemas.TeamInvitationInput(identity: "jane@example.com", role: .admin)),
            .init(.POST, "\(team)/invitations/\(invitation.uuidString)/revoke"),
            .init(.GET, "\(team)/invitation-candidates?query=jane"),
            .init(.GET, "\(team)/invitation-identity?identity=jane"),
            .init(.GET, "\(apiBasePath)/team-invitations/policy"),
            .init(.POST, "\(apiBasePath)/team-invitations/accept")
        ]
    }

    @Test
    func callersWithoutAuthorityChangeNothing() async throws {
        try await TeamFixtures.withApp(teamInvitations: TeamInvitationTests.emailDomains) { app in
            let tokens = [
                try await TeamFixtures.token("member", groups: ["/Lab/researcher"]),
                try await TeamFixtures.token("other-administrator", groups: ["/Other/admin"])
            ]
            let participant = try await TestApp.signToken(
                keys: TeamFixtures.keys(), realm: .participant, subject: "participant", roles: [TestApp.participantRole], clientID: "trove-app"
            )
            let team = try await GroupFixtures.createGroup(on: app.db, name: "Lab").requireId()
            try await GroupFixtures.createGroup(on: app.db, name: "Other")
            let invitation = try await TeamFixtures.invite("inviter", identity: "jane@example.com", to: team, on: app.db)
            for request in Self.authRequests(group: team, invitation: invitation) {
                try await request.expectStatus(.unauthorized, on: app, token: nil)
                try await request.expectStatus(.forbidden, on: app, token: participant)
                // Every researcher reads the policy and accepts their own invitations.
                guard !request.path.contains("/team-invitations/") else { continue }
                for token in tokens {
                    try await request.expectStatus(.forbidden, on: app, token: token)
                }
            }
            #expect(try await TeamFixtures.auditRows(on: app.db).isEmpty)
            let sql = try #require(app.db as? any SQLDatabase)
            let pending = try await sql.raw("SELECT count(*) AS count FROM team_invitations WHERE revoked_at IS NULL").first()
            #expect(try pending?.decode(column: "count", as: Int.self) == 2)
        }
    }

    @Test
    func aFailedAuditWriteRollsBackTheChange() async throws {
        try await TeamFixtures.withApp(teamInvitations: TeamInvitationTests.emailDomains) { app in
            let token = try await TeamFixtures.token("administrator", groups: ["/Lab/admin"])
            let team = try await GroupFixtures.createGroup(on: app.db, name: "Lab").requireId()
            let invitation = try await TeamFixtures.invite("inviter", identity: "joe@example.com", to: team, on: app.db)
            try await TestDatabase.rejectAuditInserts(on: app.db)
            for request in Self.authRequests(group: team, invitation: invitation) where [.POST].contains(request.method) {
                guard !request.path.hasSuffix("/accept") else { continue }
                let response = try await request.send(on: app, token: token)
                #expect(response.status == .internalServerError, "\(request.method.rawValue) \(request.path) answered \(response.status.code)")
            }
            let joe = try await TeamFixtures.token("joe", email: "joe@example.com", person: .init(emailVerified: true))
            let accepted = try await app.sendRequest(.POST, "\(apiBasePath)/team-invitations/accept") { $0.bearerAuth(joe) }
            #expect(accepted.status == .internalServerError, "\(accepted.status.code) \(accepted.body.string)")
            let sql = try #require(app.db as? any SQLDatabase)
            let pending = try await sql.raw("SELECT count(*) AS count FROM team_invitations WHERE revoked_at IS NULL AND accepted_at IS NULL").first()
            #expect(try pending?.decode(column: "count", as: Int.self) == 2)
            #expect(try await TeamAuthority.isMember(.init(issuer: TestApp.researcherIssuer, subject: "joe"), on: app.db) == false)
            let recorded = try await sql.raw("SELECT count(*) AS count FROM researcher_identities WHERE subject = 'joe'").first()
            #expect(try recorded?.decode(column: "count", as: Int.self) == 0)
        }
    }
}
