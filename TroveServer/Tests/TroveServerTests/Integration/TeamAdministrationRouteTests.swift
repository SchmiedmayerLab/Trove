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
import Testing
import TroveAPIServer
@testable import TroveServer
import Vapor
import VaporTesting


/// Every team administration route denies callers without authority before it changes or reads anything, and a
/// change whose audit event cannot be written changes nothing.
struct TeamAdministrationRouteTests {
    static func authRequests(group: UUID = dummyUUID) -> [AuthRouteRequest] {
        [
            .init(.GET, "\(apiBasePath)/platform/teams"),
            .init(.POST, "\(apiBasePath)/platform/teams", body: Components.Schemas.TeamInput(name: "Created")),
            .init(.PATCH, "\(apiBasePath)/groups/\(group.uuidString)", body: Components.Schemas.TeamUpdate(icon: "flask-conical"))
        ]
    }

    private static func keys() async -> JWTKeyCollection {
        let keys = JWTKeyCollection()
        await keys.add(hmac: HMACKey(from: TestApp.testSecret), digestAlgorithm: .sha256, kid: "test-key")
        return keys
    }

    @Test
    func callersWithoutAuthorityChangeNothing() async throws {
        try await TeamFixtures.withApp { app in
            let tokens = [
                try await TeamFixtures.token("member", groups: ["/Lab/researcher"]),
                try await TeamFixtures.token("stranger"),
                try await TeamFixtures.token("former-administrator", roles: [TeamFixtures.platformAdminRole]),
                try await TeamFixtures.platformToken(TeamFixtures.disabledAccount)
            ]
            let team = try await GroupFixtures.createGroup(on: app.db, name: "Lab", icon: "tree-pine").requireId()
            let participant = try await TestApp.signToken(
                keys: Self.keys(), realm: .participant, subject: "participant", roles: [TestApp.participantRole], clientID: "trove-app"
            )
            for request in Self.authRequests(group: team) {
                try await request.expectStatus(.unauthorized, on: app, token: nil)
                for token in tokens + [participant] {
                    try await request.expectStatus(.forbidden, on: app, token: token)
                }
            }
            let stored = try #require(try await Group.find(team, on: app.db))
            #expect(stored.icon == "tree-pine")
            #expect(try await Group.query(on: app.db).count() == 1)
            #expect(try await TeamFixtures.auditRows(on: app.db).isEmpty)
        }
    }

    @Test
    func anExpiredTokenIsRefused() async throws {
        try await TeamFixtures.withApp { app in
            let team = try await GroupFixtures.createGroup(on: app.db, name: "Lab").requireId()
            let expired = try await TeamFixtures.token(
                TeamFixtures.platformAdministrator, roles: [TeamFixtures.platformAdminRole], expiration: Date().addingTimeInterval(-60)
            )
            for request in Self.authRequests(group: team) {
                try await request.expectStatus(.unauthorized, on: app, token: expired)
            }
            #expect(try await TeamFixtures.auditRows(on: app.db).isEmpty)
        }
    }

    @Test
    func aFailedAuditWriteRollsBackTheChange() async throws {
        try await TeamFixtures.withApp { app in
            let team = try await GroupFixtures.createGroup(on: app.db, name: "Lab", icon: "tree-pine").requireId()
            try await TestDatabase.rejectAuditInserts(on: app.db)
            let token = try await TeamFixtures.platformToken()
            for request in Self.authRequests(group: team) where request.method != .GET {
                let response = try await request.send(on: app, token: token)
                // The change itself is authorized, so only the failed audit write refuses it.
                #expect(response.status == .internalServerError, "\(request.method.rawValue) \(request.path) answered \(response.status.code)")
            }
            let stored = try #require(try await Group.find(team, on: app.db))
            #expect(stored.icon == "tree-pine")
            #expect(try await Group.query(on: app.db).count() == 1)
        }
    }
}
