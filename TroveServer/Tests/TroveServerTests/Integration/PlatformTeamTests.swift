//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Fluent
import Foundation
import Testing
import TroveAPIServer
@testable import TroveServer
import Vapor
import VaporTesting


/// Platform administrators list all teams and create teams.
struct PlatformTeamTests {
    private static func create(_ input: Components.Schemas.TeamInput, token: String, app: Application) async throws -> TestingHTTPResponse {
        try await app.sendRequest(.POST, "\(apiBasePath)/platform/teams") { request in
            request.bearerAuth(token)
            try request.encodeJSONBody(input)
        }
    }

    private static func list(limit: Int, token: String, app: Application, after: String? = nil) async throws -> Components.Schemas.PlatformTeamPage {
        let cursor = after.map { "&afterGroupId=\($0)" } ?? ""
        let response = try await app.sendRequest(.GET, "\(apiBasePath)/platform/teams?limit=\(limit)\(cursor)") { $0.bearerAuth(token) }
        try #require(response.status == .ok)
        return try response.content.decode(Components.Schemas.PlatformTeamPage.self)
    }

    @Test
    func platformAdministratorsCreateTeamsWithoutMembers() async throws {
        try await TeamFixtures.withApp { app in
            let token = try await TeamFixtures.platformToken()
            // Decomposed input is stored in NFC without the surrounding white space.
            let response = try await Self.create(.init(name: "  Caf\u{0065}\u{0301} Lab\n"), token: token, app: app)
            #expect(response.status == .created)
            let team = try response.content.decode(Components.Schemas.Team.self)
            #expect(Array(team.name.utf8) == Array("Caf\u{00E9} Lab".utf8))
            #expect(team.icon == "tree-pine")
            let id = try #require(UUID(uuidString: team.id))
            #expect(try await TeamFixtures.auditRows(on: app.db) == [
                .init(action: "team.created", actor: TeamFixtures.platformAdministrator, group: id, target: id, version: nil)
            ])
            let administrator = AuditActor(issuer: TestApp.researcherIssuer, subject: TeamFixtures.platformAdministrator)
            #expect(try await !TeamAuthority.isMember(administrator, on: app.db))
            let withIcon = try await Self.create(.init(name: "Second", icon: "flask-conical"), token: token, app: app)
            #expect(try withIcon.content.decode(Components.Schemas.Team.self).icon == "flask-conical")
            let page = try await Self.list(limit: 50, token: token, app: app)
            #expect(Set(page.teams.map(\.name)) == ["Caf\u{00E9} Lab", "Second"])
            #expect(page.nextAfterGroupId == nil)
        }
    }

    @Test
    func namesThatCollideInNFCAreRefused() async throws {
        try await TeamFixtures.withApp { app in
            // A stored name in decomposed form, as the development seed command may write it.
            try await GroupFixtures.createGroup(on: app.db, name: "Caf\u{0065}\u{0301}")
            let token = try await TeamFixtures.platformToken()
            #expect(try await Self.create(.init(name: "Caf\u{00E9}"), token: token, app: app).status == .conflict)
            #expect(try await Self.create(.init(name: "Caf\u{0065}\u{0301}"), token: token, app: app).status == .conflict)
            #expect(try await Group.query(on: app.db).count() == 1)
            #expect(try await TeamFixtures.auditRows(on: app.db).isEmpty)
        }
    }

    @Test(arguments: [
        "", "   ", "Lab/admin", "Lab\u{0007}", "Lab\u{200B}", "Lab\u{202E}x", "Lab\u{2028}x", String(repeating: "x", count: 101),
        "Team\u{00A0}A", "Team  A", "Team\u{3164}A", "Lab\u{034F}", "Lab\u{FE0F}"
    ])
    func invalidNamesAreRefused(name: String) async throws {
        try await TeamFixtures.withApp { app in
            let token = try await TeamFixtures.platformToken()
            #expect(try await Self.create(.init(name: name), token: token, app: app).status == .badRequest)
            #expect(try await Group.query(on: app.db).count() == 0)
        }
    }

    @Test(arguments: ["heart.fill", "Tree", "-tree", "tree-", "tree--pine", "", String(repeating: "a", count: 65)])
    func invalidIconsAreRefused(icon: String) async throws {
        try await TeamFixtures.withApp { app in
            let token = try await TeamFixtures.platformToken()
            #expect(try await Self.create(.init(name: "Lab", icon: icon), token: token, app: app).status == .badRequest)
            #expect(try await Group.query(on: app.db).count() == 0)
        }
    }

    @Test
    func teamsArePagedByID() async throws {
        try await TeamFixtures.withApp { app in
            for name in ["One", "Two", "Three"] {
                try await GroupFixtures.createGroup(on: app.db, name: name)
            }
            let token = try await TeamFixtures.platformToken()
            let first = try await Self.list(limit: 2, token: token, app: app)
            #expect(first.teams.count == 2)
            let cursor = try #require(first.nextAfterGroupId)
            let second = try await Self.list(limit: 2, token: token, app: app, after: cursor)
            #expect(second.teams.count == 1)
            #expect(second.nextAfterGroupId == nil)
            let ids = (first.teams + second.teams).compactMap { UUID(uuidString: $0.id) }
            #expect(ids == ids.sorted { $0.uuidString < $1.uuidString })
            #expect(Set(ids).count == 3)
            for limit in [0, 101] {
                let response = try await app.sendRequest(.GET, "\(apiBasePath)/platform/teams?limit=\(limit)") { $0.bearerAuth(token) }
                #expect(response.status == .badRequest)
            }
        }
    }

    @Test
    func othersCannotListOrCreateTeams() async throws {
        try await TeamFixtures.withApp { app in
            let tokens = [
                try await TeamFixtures.token("administrator", groups: ["/Lab/admin"]),
                try await TeamFixtures.token("member", groups: ["/Lab/researcher"]),
                try await TeamFixtures.token("stranger"),
                // The role in the token without the live role.
                try await TeamFixtures.token("former-administrator", roles: [TeamFixtures.platformAdminRole]),
                // The live role of a disabled account.
                try await TeamFixtures.platformToken(TeamFixtures.disabledAccount)
            ]
            try await GroupFixtures.createGroup(on: app.db, name: "Lab")
            for token in tokens {
                #expect(try await Self.create(.init(name: "Other"), token: token, app: app).status == .forbidden)
                // Paging is checked after the authorization.
                for query in ["", "?limit=0", "?afterGroupId=invalid"] {
                    let response = try await app.sendRequest(.GET, "\(apiBasePath)/platform/teams\(query)") { $0.bearerAuth(token) }
                    #expect(response.status == .forbidden)
                }
            }
            #expect(try await Group.query(on: app.db).count() == 1)
            #expect(try await TeamFixtures.auditRows(on: app.db).isEmpty)
        }
    }

    @Test
    func thePlatformRoleGrantsNoStudyOrDataAccess() async throws {
        try await TeamFixtures.withApp { app in
            let team = try await GroupFixtures.createGroup(on: app.db, name: "Lab").requireId()
            let study = try await StudyFixtures.createStudy(on: app.db, groupId: team).requireId()
            let token = try await TeamFixtures.platformToken()
            let teams = try await app.sendRequest(.GET, "\(apiBasePath)/groups") { $0.bearerAuth(token) }
            #expect(teams.status == .ok)
            #expect(try teams.content.decode([Components.Schemas.GroupResponse].self).isEmpty)
            for path in ["/groups/\(team)", "/groups/\(team)/studies", "/studies/\(study)", "/studies/\(study)/data", "/studies/\(study)/audit-events"] {
                let response = try await app.sendRequest(.GET, apiBasePath + path) { $0.bearerAuth(token) }
                #expect(response.status == .forbidden, "\(path)")
            }
        }
    }
}
