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


/// Team administrators change the icon; platform administrators also rename teams.
struct TeamSettingsTests {
    private static func update(
        _ team: UUID, _ input: Components.Schemas.TeamUpdate, token: String, app: Application
    ) async throws -> TestingHTTPResponse {
        try await app.sendRequest(.PATCH, "\(apiBasePath)/groups/\(team.uuidString)") { request in
            request.bearerAuth(token)
            try request.encodeJSONBody(input)
        }
    }

    @Test
    func teamAdministratorsChangeTheIconButNotTheName() async throws {
        try await TeamFixtures.withApp { app in
            let token = try await TeamFixtures.token("administrator", groups: ["/Lab/admin"])
            let team = try await GroupFixtures.createGroup(on: app.db, name: "Lab", icon: "tree-pine").requireId()
            let response = try await Self.update(team, .init(icon: "flask-conical"), token: token, app: app)
            #expect(response.status == .ok)
            #expect(try response.content.decode(Components.Schemas.Team.self).icon == "flask-conical")
            #expect(try await Self.update(team, .init(name: "Renamed"), token: token, app: app).status == .forbidden)
            #expect(try await Self.update(team, .init(name: "Lab", icon: "tree-pine"), token: token, app: app).status == .forbidden)
            let stored = try #require(try await Group.find(team, on: app.db))
            #expect(stored.name == "Lab")
            #expect(stored.icon == "flask-conical")
            let settings = #"{"icon":{"from":"tree-pine","to":"flask-conical"}}"#
            #expect(try await TeamFixtures.auditRows(on: app.db) == [
                .init(action: "team.settings.changed", actor: "administrator", group: team, target: team, version: settings)
            ])
        }
    }

    @Test
    func administratorsChangeOnlyTheirOwnTeam() async throws {
        try await TeamFixtures.withApp { app in
            let token = try await TeamFixtures.token("administrator", groups: ["/Lab/admin"])
            try await GroupFixtures.createGroup(on: app.db, name: "Lab", icon: "tree-pine")
            let other = try await GroupFixtures.createGroup(on: app.db, name: "Other", icon: "tree-pine").requireId()
            #expect(try await Self.update(other, .init(icon: "flask-conical"), token: token, app: app).status == .forbidden)
            #expect(try await Group.find(other, on: app.db)?.icon == "tree-pine")
            #expect(try await TeamFixtures.auditRows(on: app.db).isEmpty)
        }
    }

    @Test
    func membersAndStrangersChangeNothing() async throws {
        try await TeamFixtures.withApp { app in
            let tokens = [
                try await TeamFixtures.token("member", groups: ["/Lab/researcher", "/Lab/data-reader"]),
                try await TeamFixtures.token("stranger"),
                try await TeamFixtures.token("former-administrator", roles: [TeamFixtures.platformAdminRole])
            ]
            let team = try await GroupFixtures.createGroup(on: app.db, name: "Lab", icon: "tree-pine").requireId()
            for token in tokens {
                #expect(try await Self.update(team, .init(icon: "flask-conical"), token: token, app: app).status == .forbidden)
                #expect(try await Self.update(team, .init(name: "Renamed"), token: token, app: app).status == .forbidden)
            }
            let stored = try #require(try await Group.find(team, on: app.db))
            #expect((stored.name, stored.icon) == ("Lab", "tree-pine"))
            #expect(try await TeamFixtures.auditRows(on: app.db).isEmpty)
        }
    }

    /// The audit event of a rename between two names of the greatest length, together with an icon change, fits.
    @Test
    func renamesBetweenLongNamesAreAudited() async throws {
        try await TeamFixtures.withApp { app in
            let team = try await GroupFixtures.createGroup(on: app.db, name: "Lab", icon: "tree-pine").requireId()
            let token = try await TeamFixtures.platformToken()
            // Four-byte scalars, 100 of them in each name.
            let first = String(repeating: "\u{10400}", count: 100)
            let second = String(repeating: "\u{10401}", count: 100)
            #expect(try await Self.update(team, .init(name: first), token: token, app: app).status == .ok)
            #expect(try await Self.update(team, .init(name: second, icon: "flask-conical"), token: token, app: app).status == .ok)
            let stored = try #require(try await Group.find(team, on: app.db))
            #expect((stored.name, stored.icon) == (second, "flask-conical"))
            let versions = try await TeamFixtures.auditRows(on: app.db).compactMap(\.version)
            #expect(versions.count == 2 && versions.last?.contains(first) == true && versions.last?.contains(second) == true)
        }
    }

    /// A body without a name and an icon is refused only after the authorization.
    @Test
    func anEmptyBodyIsRefusedAfterTheAuthorization() async throws {
        try await TeamFixtures.withApp { app in
            let team = try await GroupFixtures.createGroup(on: app.db, name: "Lab").requireId()
            let stranger = try await TeamFixtures.token("stranger", groups: [])
            #expect(try await Self.update(team, .init(), token: stranger, app: app).status == .forbidden)
            #expect(try await Self.update(team, .init(), token: try await TeamFixtures.platformToken(), app: app).status == .badRequest)
        }
    }

    @Test
    func platformAdministratorsRenameTeamsAndChangeIcons() async throws {
        try await TeamFixtures.withApp { app in
            let team = try await GroupFixtures.createGroup(on: app.db, name: "Lab", icon: "tree-pine").requireId()
            let token = try await TeamFixtures.platformToken()
            let renamed = try await Self.update(team, .init(name: " Caf\u{0065}\u{0301} "), token: token, app: app)
            #expect(renamed.status == .ok)
            #expect(Array(try renamed.content.decode(Components.Schemas.Team.self).name.utf8) == Array("Caf\u{00E9}".utf8))
            let both = try await Self.update(team, .init(name: "Lab", icon: "flask-conical"), token: token, app: app)
            #expect(both.status == .ok)
            // Values equal to the stored ones change nothing.
            #expect(try await Self.update(team, .init(name: "Lab", icon: "flask-conical"), token: token, app: app).status == .ok)
            let rows = try await TeamFixtures.auditRows(on: app.db)
            // Each event records the previous and the new value of every field it changed.
            #expect(rows.map(\.version) == [
                #"{"name":{"from":"Lab","to":"Caf\#u{00E9}"}}"#,
                #"{"icon":{"from":"tree-pine","to":"flask-conical"},"name":{"from":"Caf\#u{00E9}","to":"Lab"}}"#
            ])
            #expect(rows.allSatisfy { $0.actor == TeamFixtures.platformAdministrator && $0.group == team && $0.target == team })
        }
    }

    @Test
    func aRenamedTeamKeepsItsMembers() async throws {
        try await TeamFixtures.withApp { app in
            let member = try await TeamFixtures.token("administrator", groups: ["/Lab/admin"])
            let team = try await GroupFixtures.createGroup(on: app.db, name: "Lab").requireId()
            #expect(try await Self.update(team, .init(name: "Renamed"), token: try await TeamFixtures.platformToken(), app: app).status == .ok)
            #expect(try await Self.update(team, .init(icon: "flask-conical"), token: member, app: app).status == .ok)
        }
    }

    @Test
    func namesOfOtherTeamsAreTakenAlsoInAnotherNormalizationForm() async throws {
        try await TeamFixtures.withApp { app in
            try await GroupFixtures.createGroup(on: app.db, name: "Caf\u{0065}\u{0301}")
            let team = try await GroupFixtures.createGroup(on: app.db, name: "Lab").requireId()
            let token = try await TeamFixtures.platformToken()
            #expect(try await Self.update(team, .init(name: "Caf\u{00E9}"), token: token, app: app).status == .conflict)
            #expect(try await Group.find(team, on: app.db)?.name == "Lab")
            #expect(try await TeamFixtures.auditRows(on: app.db).isEmpty)
        }
    }

    @Test
    func requestsNeedAFieldAndAKnownTeam() async throws {
        try await TeamFixtures.withApp { app in
            let team = try await GroupFixtures.createGroup(on: app.db, name: "Lab").requireId()
            let token = try await TeamFixtures.platformToken()
            #expect(try await Self.update(team, .init(), token: token, app: app).status == .badRequest)
            #expect(try await Self.update(team, .init(icon: "heart.fill"), token: token, app: app).status == .badRequest)
            #expect(try await Self.update(team, .init(name: "Lab/admin"), token: token, app: app).status == .badRequest)
            #expect(try await Self.update(UUID(), .init(icon: "flask-conical"), token: token, app: app).status == .notFound)
            let stranger = try await TeamFixtures.token("stranger")
            #expect(try await Self.update(UUID(), .init(icon: "flask-conical"), token: stranger, app: app).status == .forbidden)
        }
    }
}
