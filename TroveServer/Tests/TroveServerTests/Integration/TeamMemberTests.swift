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


/// Administrators of a team and platform administrators list members, change their roles and remove them.
struct TeamMemberTests {
    static func members(_ team: UUID, token: String, app: Application, query: String = "") async throws -> TestingHTTPResponse {
        try await app.sendRequest(.GET, "\(apiBasePath)/groups/\(team)/members\(query)") { $0.bearerAuth(token) }
    }

    static func setRole(
        _ role: Components.Schemas.TeamRole, of membership: UUID, in team: UUID, token: String, app: Application
    ) async throws -> TestingHTTPResponse {
        try await app.sendRequest(.PATCH, "\(apiBasePath)/groups/\(team)/members/\(membership)") { request in
            request.bearerAuth(token)
            try request.encodeJSONBody(Components.Schemas.TeamMemberRoleInput(role: role))
        }
    }

    static func remove(_ membership: UUID, from team: UUID, token: String, app: Application) async throws -> TestingHTTPResponse {
        try await app.sendRequest(.POST, "\(apiBasePath)/groups/\(team)/members/\(membership)/remove") { $0.bearerAuth(token) }
    }

    @Test
    func administratorsAndPlatformAdministratorsListActiveMembers() async throws {
        try await TeamFixtures.withApp { app in
            let administrator = try await TeamFixtures.token("administrator", groups: ["/Lab/admin"])
            let member = try await TeamFixtures.token("member", groups: ["/Lab/researcher"])
            try await TeamFixtures.assign(["/Lab/researcher"], to: "former")
            let team = try await GroupFixtures.createGroup(on: app.db, name: "Lab").requireId()
            try await TeamFixtures.removeMembership(from: team, on: app.db, of: "former")
            for token in [administrator, try await TeamFixtures.platformToken()] {
                let response = try await Self.members(team, token: token, app: app)
                #expect(response.status == .ok)
                let page = try response.content.decode(Components.Schemas.TeamMemberPage.self)
                #expect(Set(page.members.map(\.role)) == [.admin, .researcher])
                #expect(page.members.count == 2)
                #expect(page.nextAfter == nil)
            }
            let first = try await Self.members(team, token: administrator, app: app, query: "?limit=1").content
                .decode(Components.Schemas.TeamMemberPage.self)
            let cursor = try #require(first.nextAfter)
            let second = try await Self.members(team, token: administrator, app: app, query: "?limit=1&after=\(cursor)").content
                .decode(Components.Schemas.TeamMemberPage.self)
            #expect(first.members.count == 1 && second.members.count == 1 && second.nextAfter == nil)
            #expect(first.members[0].id != second.members[0].id)
            for token in [member, try await TeamFixtures.token("stranger")] {
                #expect(try await Self.members(team, token: token, app: app).status == .forbidden)
                // Paging is checked after the authorization.
                #expect(try await Self.members(team, token: token, app: app, query: "?limit=0").status == .forbidden)
            }
            #expect(try await Self.members(team, token: administrator, app: app, query: "?limit=0").status == .badRequest)
        }
    }

    @Test
    func administratorsChangeRolesWithAnAuditEvent() async throws {
        try await TeamFixtures.withApp { app in
            let token = try await TeamFixtures.token("administrator", groups: ["/Lab/admin"])
            try await TeamFixtures.assign(["/Lab/researcher"], to: "member")
            let team = try await GroupFixtures.createGroup(on: app.db, name: "Lab").requireId()
            let member = try await TeamFixtures.membership(of: "member", in: team, on: app.db)
            let promoted = try await Self.setRole(.admin, of: member, in: team, token: token, app: app)
            #expect(promoted.status == .ok)
            #expect(try promoted.content.decode(Components.Schemas.TeamMember.self).role == .admin)
            #expect(try await TeamAuthority.role(of: .init(issuer: TestApp.researcherIssuer, subject: "member"), in: team, on: app.db) == .admin)
            // Setting the current role changes nothing.
            #expect(try await Self.setRole(.admin, of: member, in: team, token: token, app: app).status == .ok)
            #expect(try await Self.setRole(.researcher, of: member, in: team, token: token, app: app).status == .ok)
            #expect(try await TeamFixtures.auditRows(on: app.db) == [
                .init(action: "team.member.role.changed", actor: "administrator", group: team, target: member, version: "admin"),
                .init(action: "team.member.role.changed", actor: "administrator", group: team, target: member, version: "researcher")
            ])
            #expect(try await Self.setRole(.admin, of: UUID(), in: team, token: token, app: app).status == .notFound)
        }
    }

    @Test
    func theLastAdministratorStaysForEveryCaller() async throws {
        try await TeamFixtures.withApp { app in
            let administrator = try await TeamFixtures.token("administrator", groups: ["/Lab/admin"])
            try await TeamFixtures.assign(["/Lab/researcher"], to: "member")
            let team = try await GroupFixtures.createGroup(on: app.db, name: "Lab").requireId()
            let last = try await TeamFixtures.membership(of: "administrator", in: team, on: app.db)
            let member = try await TeamFixtures.membership(of: "member", in: team, on: app.db)
            let platform = try await TeamFixtures.platformToken()
            for token in [administrator, platform] {
                #expect(try await Self.setRole(.researcher, of: last, in: team, token: token, app: app).status == .conflict)
                #expect(try await Self.remove(last, from: team, token: token, app: app).status == .conflict)
            }
            #expect(try await TeamFixtures.auditRows(on: app.db).isEmpty)
            // A platform administrator restores a second administrator by promoting a member; then the first may go.
            #expect(try await Self.setRole(.admin, of: member, in: team, token: platform, app: app).status == .ok)
            #expect(try await Self.remove(last, from: team, token: platform, app: app).status == .ok)
            #expect(try await TeamFixtures.auditRows(on: app.db).map(\.action) == ["team.member.role.changed", "team.member.removed"])
            #expect(try await TeamFixtures.auditRows(on: app.db).allSatisfy { $0.actor == TeamFixtures.platformAdministrator })
        }
    }

    @Test
    func aRemovalEndsTheMembershipItsGrantsAndItsPendingInvitations() async throws {
        try await TeamFixtures.withApp { app in
            let token = try await TeamFixtures.token("administrator", groups: ["/Lab/admin"])
            let reader = try await TeamFixtures.token("member", groups: ["/Lab/researcher", "/Lab/data-reader", "/Lab/audit-reader"])
            let team = try await GroupFixtures.createGroup(on: app.db, name: "Lab").requireId()
            let other = try await GroupFixtures.createGroup(on: app.db, name: "Other").requireId()
            let first = try await StudyFixtures.createStudy(on: app.db, groupId: team).requireId()
            let second = try await StudyFixtures.createStudy(on: app.db, groupId: team, title: "Second").requireId()
            let member = try await TeamFixtures.membership(of: "member", in: team, on: app.db)
            let invitation = try await TeamFixtures.invite("member", identity: "member@example.com", to: team, on: app.db)
            try await TeamFixtures.invite("member-elsewhere", identity: "member@example.com", to: other, on: app.db)
            #expect(try await app.sendRequest(.GET, "\(apiBasePath)/studies/\(first)/data") { $0.bearerAuth(reader) }.status == .ok)

            let response = try await Self.remove(member, from: team, token: token, app: app)
            #expect(response.status == .ok)
            let removed = try response.content.decode(Components.Schemas.TeamMember.self)
            let removedAt = try #require(removed.removedAt)
            #expect(try await app.sendRequest(.GET, "\(apiBasePath)/studies/\(first)/data") { $0.bearerAuth(reader) }.status == .forbidden)
            #expect(try await StudyAccessRepository.active(study: first, on: app.db).isEmpty)
            #expect(try await StudyAccessRepository.active(study: second, on: app.db).isEmpty)
            let sql = try #require(app.db as? any SQLDatabase)
            let pending = try await sql.raw("""
                SELECT id FROM team_invitations WHERE revoked_at IS NULL AND accepted_at IS NULL ORDER BY id
                """)
                .all(decodingColumn: "id", as: UUID.self)
            // The other identity's invitation to this team and the invitation to the other team stay.
            #expect(pending.count == 3 && !pending.contains(invitation))

            let events = try await TeamFixtures.auditRows(on: app.db)
            #expect(Set(events.map(\.action)) == ["team.invitation.revoked", "team.member.removed"])
            #expect(events.first { $0.action == "team.invitation.revoked" }?.target == invitation)
            let studies = try await TeamFixtures.studyAuditRows(on: app.db)
            #expect(studies.count == 4 && studies.allSatisfy { $0.action == "study.access.revoked" && $0.actor == "administrator" })
            #expect(Set(studies.map(\.study)) == [first, second])
            #expect(Set(studies.compactMap(\.version)) == ["data-reader", "audit-reader"])

            // A retry returns the original removal and writes nothing.
            let retry = try await Self.remove(member, from: team, token: token, app: app)
            #expect(try retry.content.decode(Components.Schemas.TeamMember.self).removedAt == removedAt)
            #expect(try await TeamFixtures.auditRows(on: app.db).count == 2)
            #expect(try await Self.setRole(.admin, of: member, in: team, token: token, app: app).status == .conflict)
        }
    }
}
