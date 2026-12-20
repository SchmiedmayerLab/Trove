// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Crypto
import Fluent
import Foundation
import SQLKit
import Testing
@testable import TroveServer
import Vapor


extension InferenceConnectionServiceTests {
    @Test
    func canonicallyEquivalentRouteIDCannotSelectAnotherRegistration() async throws {
        let configured = "route-\u{00E9}"
        let unconfigured = "route-e\u{0301}"
        #expect(configured == unconfigured && !configured.utf8.elementsEqual(unconfigured.utf8))
        let fixture = Fixture(revokeOnSecondSend: false)
        try await TestApp.withApp { app, _ in
            let database = app.db
            let group = try await GroupFixtures.createGroup(on: database, id: Fixture.teamID, name: "Inference").requireId()
            try await InferenceConnectionServiceTests.grantActors(on: database)
            let sql = try #require(database as? any SQLDatabase)
            let digest = String(repeating: "a", count: 64)
            for routeID in [configured, unconfigured] {
                try await sql.raw("""
                    INSERT INTO inference_route_registrations (id, route_id, generation, route_revision, evidence_sha256, upstream_allowance_id)
                    VALUES (\(bind: UUID()), \(bind: routeID), 1, 'approved-revision', \(bind: digest), 'synthetic-pool')
                    """)
                    .run()
            }
            let service = try Self.configuredService(fixture, database: database, generation: 1, routeID: configured)
            try await service.validateRouteRegistrations()
            try await AuthContext.$current.withValue(Self.actor()) {
                await #expect(throws: InferenceConnectionService.Failure.unavailable) {
                    try await service.create(groupID: group, routeID: unconfigured, label: "Alias")
                }
                let created = try await service.create(groupID: group, routeID: configured, label: "Exact")
                #expect(try await service.metadata(groupID: group, connectionID: created).status == .awaitingCredential)
                let second = try Self.configuredService(fixture, database: database, generation: 1, routeID: unconfigured)
                let both = InferenceConnectionService(
                    database: database,
                    authorization: service.authorization,
                    routes: service.routes.merging(second.routes) { first, _ in first }
                )
                try await both.validateRouteRegistrations()
                #expect(both.routes.count == 2)
                let other = try await both.create(groupID: group, routeID: unconfigured, label: "Other")
                let stored = try await both.metadata(groupID: group, connectionID: other)
                #expect(stored.routeID.utf8.elementsEqual(unconfigured.utf8))
            }
        }
    }

    @Test
    func anotherTeamsRouteCannotCreateAConnectionOrCommand() async throws {
        let fixture = Fixture(revokeOnSecondSend: false)
        let authentication = try CredentialEncryption(currentKeyID: "fixture", keys: ["fixture": SymmetricKey(size: .bits256)])
        try await TestApp.withApp { app, _ in
            let group = try await GroupFixtures.createGroup(on: app.db, id: Fixture.teamID, name: "Inference").requireId()
            try await InferenceConnectionServiceTests.grantActors(on: app.db)
            let service = try await Self.service(fixture, database: app.db, ownerGroupID: UUID())
            let target = InferenceConnectionService.CredentialTarget.create(routeID: "registered", label: "Study authoring")
            try await AuthContext.$current.withValue(Self.actor()) {
                await #expect(throws: InferenceConnectionService.Failure.unavailable) {
                    try await service.writeCredential(
                        groupID: group, target: target, credential: Data("synthetic-key".utf8), requestID: UUID(), authentication: authentication
                    )
                }
            }
            let sql = try #require(app.db as? any SQLDatabase)
            let counts: SQLQueryString = """
                SELECT (SELECT COUNT(*) FROM inference_connections)
                    + (SELECT COUNT(*) FROM inference_credential_commands)
                    + (SELECT COUNT(*) FROM audit_events WHERE action = 'inference.connection.created') AS writes
                """
            let row = try #require(try await sql.raw(counts).first())
            #expect(try row.decode(column: "writes", as: Int.self) == 0)
            #expect(fixture.starts == 0)
        }
    }
}
