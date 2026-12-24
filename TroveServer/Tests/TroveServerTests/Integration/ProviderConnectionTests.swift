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
import VaporTesting


struct ProviderConnectionTests {
    private static func expectOneWorkerSourceWithoutInstallations(on database: any Database) async throws {
        let sql = try #require(database as? any SQLDatabase)
        let sources = try #require(try await sql.raw("SELECT COUNT(*) AS count FROM source_bindings WHERE kind = 'server-worker'").first())
        #expect(try sources.decode(column: "count", as: Int.self) == 1)
        let installations = try #require(try await sql.raw("SELECT COUNT(*) AS count FROM source_installations").first())
        #expect(try installations.decode(column: "count", as: Int.self) == 0)
    }

    /// Gives a connection's feed the progress of accepted passes.
    private static func advanceFeed(of connection: UUID, on database: any Database) async throws {
        let sql = try ProviderSQL.sql(database)
        let id = try await ProviderCheckpointStore(connectionID: connection, sql: sql).ensureFeed(now: Date())
        try await sql.raw("""
            UPDATE provider_checkpoints SET changed_since = 1000, accepted_through = \(bind: Date()) WHERE id = \(bind: id)
            """)
            .run()
    }

    /// The connection of another account starts without progress and leaves the earlier feed alone.
    private static func expectOwnFeed(of connection: UUID, besides earlier: UUID, on database: any Database) async throws {
        let sql = try ProviderSQL.sql(database)
        let store = ProviderCheckpointStore(connectionID: connection, sql: sql)
        let initial = try await store.feed()
        #expect(initial == nil)
        _ = try await store.ensureFeed(now: Date())
        let started = try #require(try await store.feed())
        let retained = try #require(try await ProviderCheckpointStore(connectionID: earlier, sql: sql).feed())
        #expect(started.id != retained.id && started.acceptedThrough == nil)
        #expect(retained.changedSince == 1000 && retained.acceptedThrough != nil)
    }

    @Test
    func unconfiguredDeploymentOffersNoConnectionsWithoutFailing() async throws {
        try await TestApp.withApp(token: .participant(subject: "test-participant")) { app, token in
            try await ParticipantFixtures.createParticipant(on: app.db)
            try await app.test(.GET, "\(apiBasePath)/participant/provider-connections", beforeRequest: { request in
                request.bearerAuth(token)
            }) { response in
                #expect(response.status == .ok)
                #expect(response.headers.first(name: .cacheControl) == "no-store")
                let connections = try response.content.decode([Components.Schemas.ProviderConnection].self)
                #expect(connections.isEmpty)
            }
            try await app.test(.GET, "\(apiBasePath)/participant/provider-registrations", beforeRequest: { request in
                request.bearerAuth(token)
            }) { response in
                #expect(response.status == .ok)
                let registrations = try response.content.decode([Components.Schemas.ProviderRegistration].self)
                #expect(registrations.isEmpty)
            }
            try await app.test(.GET, "\(apiBasePath)/participant/provider-connections") { response in
                #expect(response.status == .unauthorized)
            }
        }
    }

    @Test
    func reconnectKeepsSourceIdentityAndDifferentAccountsRequireExplicitDisconnect() async throws {
        try await TestApp.withApp { app, _ in
            try await ParticipantFixtures.createParticipant(on: app.db)
            let authorization = ProviderFixture.Authorization()
            let service = try ProviderFixture.service(on: app, authorization: authorization)
            let registration = try ProviderFixture.registration()
            try await ProviderRegistrationStore(database: app.db).configure(
                registration, approved: true, audit: ClinicalEventStoreTests.researcher.auditContext
            )
            try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                let link = try await service.start(registrationID: registration.id, redirectID: "native")
                let state = try ProviderFixture.state(link)
                let first = try await service.complete(id: link.id, state: state, code: "synthetic-code")
                let replay = try await service.complete(id: link.id, state: state, code: "synthetic-code")
                #expect(replay.sourceID == first.sourceID)
                #expect(await authorization.exchanges == 1)
                _ = try await service.disconnect(id: first.id)
                let relink = try await service.start(registrationID: registration.id, redirectID: "native")
                let second = try await service.complete(id: relink.id, state: ProviderFixture.state(relink), code: "synthetic-new-code")
                #expect(first.id == second.id && first.sourceID == second.sourceID)
                #expect(second.generation > first.generation)
                await authorization.setAccount("456")
                let different = try await service.start(registrationID: registration.id, redirectID: "native")
                await #expect(throws: ProviderFailure.ambiguousAccount) {
                    try await service.complete(id: different.id, state: ProviderFixture.state(different), code: "synthetic-other-code")
                }
                try await Self.advanceFeed(of: first.id, on: app.db)
                _ = try await service.disconnect(id: second.id)
                let replacement = try await service.start(registrationID: registration.id, redirectID: "native")
                let third = try await service.complete(
                    id: replacement.id, state: ProviderFixture.state(replacement), code: "synthetic-replacement-code"
                )
                #expect(third.id != first.id && third.sourceID == first.sourceID)
                try await Self.expectOwnFeed(of: third.id, besides: first.id, on: app.db)
                try await Self.expectOneWorkerSourceWithoutInstallations(on: app.db)
            }
        }
    }

    @Test
    func wrongStateAndUnknownExchangeCannotRedispatchCode() async throws {
        try await TestApp.withApp { app, _ in
            try await ParticipantFixtures.createParticipant(on: app.db)
            let authorization = ProviderFixture.Authorization()
            let service = try ProviderFixture.service(on: app, authorization: authorization)
            let registration = try ProviderFixture.registration()
            try await ProviderRegistrationStore(database: app.db).configure(
                registration, approved: true, audit: ClinicalEventStoreTests.researcher.auditContext
            )
            try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                let link = try await service.start(registrationID: registration.id, redirectID: "native")
                await #expect(throws: ProviderFailure.invalidLink) {
                    try await service.complete(id: link.id, state: String(repeating: "x", count: 43), code: "synthetic-code")
                }
                #expect(await authorization.exchanges == 0)
                await authorization.setExchangeFailure()
                await #expect(throws: ProviderFailure.unavailable) {
                    try await service.complete(id: link.id, state: ProviderFixture.state(link), code: "synthetic-code")
                }
                await #expect(throws: ProviderFailure.reauthorizationRequired) {
                    try await service.complete(id: link.id, state: ProviderFixture.state(link), code: "synthetic-code")
                }
                #expect(await authorization.exchanges == 1)
            }
        }
    }

    @Test
    func unregisteredRedirectStoresNoLink() async throws {
        try await TestApp.withApp { app, _ in
            try await ParticipantFixtures.createParticipant(on: app.db)
            let service = try ProviderFixture.service(on: app, authorization: .init())
            let registration = try ProviderFixture.registration()
            try await ProviderRegistrationStore(database: app.db).configure(
                registration, approved: true, audit: ClinicalEventStoreTests.researcher.auditContext
            )
            await #expect(throws: ProviderFailure.invalidLink) {
                try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                    try await service.start(registrationID: registration.id, redirectID: "unregistered")
                }
            }
            let stored = try await ProviderSQL.sql(app.db).raw("SELECT id FROM provider_link_intents").all().count
            #expect(stored == 0)
        }
    }

    @Test
    func anotherParticipantCannotCompleteALink() async throws {
        try await TestApp.withApp { app, _ in
            try await ParticipantFixtures.createParticipant(on: app.db)
            try await ParticipantFixtures.createParticipant(on: app.db, identityProviderId: "other-participant")
            let authorization = ProviderFixture.Authorization()
            let service = try ProviderFixture.service(on: app, authorization: authorization)
            let registration = try ProviderFixture.registration()
            try await ProviderRegistrationStore(database: app.db).configure(
                registration, approved: true, audit: ClinicalEventStoreTests.researcher.auditContext
            )
            let owner = ClinicalEventStoreTests.participant
            let other = AuthContext(
                issuer: owner.issuer,
                subject: "other-participant",
                email: "other@example.test",
                roles: [TestApp.participantRole],
                groups: [],
                researcherRole: TestApp.researcherRole,
                participantRole: TestApp.participantRole
            )
            let link = try await AuthContext.$current.withValue(owner) {
                try await service.start(registrationID: registration.id, redirectID: "native")
            }
            let state = try ProviderFixture.state(link)
            await #expect(throws: ProviderFailure.invalidLink) {
                try await AuthContext.$current.withValue(other) {
                    try await service.complete(id: link.id, state: state, code: "synthetic-code")
                }
            }
            #expect(await authorization.exchanges == 0)
            #expect(try await ProviderSQL.sql(app.db).raw("SELECT id FROM provider_connections").all().isEmpty)

            // The refused attempt leaves the link usable for the participant who started it.
            let connection = try await AuthContext.$current.withValue(owner) {
                try await service.complete(id: link.id, state: state, code: "synthetic-code")
            }
            #expect(await authorization.exchanges == 1)
            #expect(connection.registrationID == registration.id)
        }
    }

    @Test
    func googleAuthorizationUsesOneExplicitOfflineGrantAndPKCEChallenge() async throws {
        try await TestApp.withApp { app, _ in
            try await ParticipantFixtures.createParticipant(on: app.db)
            let service = try ProviderFixture.service(on: app, authorization: .init())
            let registration = ProviderRegistration(
                id: UUID(),
                provider: .googleHealthAPI,
                displayName: "Synthetic Google",
                controller: "test-controller",
                region: "test-region",
                clientID: "synthetic-client",
                redirects: [.init(id: "native", uri: try #require(URL(string: "https://example.test/oauth/callback")))],
                scopes: ["https://www.googleapis.com/auth/googlehealth.health_metrics_and_measurements.readonly"],
                sourceTokens: ["weight"],
                supportsPKCE: true
            )
            try await ProviderRegistrationStore(database: app.db).configure(
                registration, approved: true, audit: ClinicalEventStoreTests.researcher.auditContext
            )
            let link = try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                try await service.start(registrationID: registration.id, redirectID: "native")
            }
            let items = try #require(URLComponents(url: link.authorizationURL, resolvingAgainstBaseURL: false)?.queryItems)
            #expect(Set(items.map(\.name)).count == items.count)
            #expect(items.first(where: { $0.name == "access_type" })?.value == "offline")
            #expect(items.first(where: { $0.name == "prompt" })?.value == "consent")
            #expect(items.first(where: { $0.name == "code_challenge_method" })?.value == "S256")
            #expect(items.first(where: { $0.name == "code_challenge" })?.value?.count == 43)
        }
    }
}
