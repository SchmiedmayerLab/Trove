// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit
import Testing
@testable import TroveServer
import Vapor


extension InferenceProvisioningTests {
    @Test
    func aDefaultThatAnAdministratorSelectedIsKept() async throws {
        try await Self.withApp { app in
            let provider = Provider()
            _ = try await Self.provisioning(Self.routeJSON(teams: [Self.lab]), provider: provider, on: app).run()
            // An administrator selects the route again, which records the administrator as the default's actor.
            let sql = try #require(app.db as? any SQLDatabase)
            let selection = try await InferencePlatformDefault.read(on: sql)
            let evidence = try #require(Self.configuration(Self.routeJSON(teams: [Self.lab])).routes.first).evidenceSHA256()
            let revision = UUID()
            try await app.db.transaction { transaction in
                let sql = try #require(transaction as? any SQLDatabase)
                try await TeamRows.useReadCommitted(on: transaction)
                let receipt = try await AuditRepository.recordMutation(.init(
                    context: .init(actor: .init(issuer: TestApp.researcherIssuer, subject: TeamFixtures.platformAdministrator)),
                    action: .inferencePlatformDefaultChanged,
                    scope: .platform,
                    target: .init(id: revision, version: "\(selection.revision.uuidString.lowercased()):gateway:1:\(evidence)")
                ), on: transaction)
                try await sql.raw("""
                    UPDATE inference_platform_default SET revision = \(bind: revision), route_id = 'gateway', route_generation = 1,
                        audit_id = \(bind: receipt.id)
                    WHERE singleton = 1
                    """)
                    .run()
            }
            let next = Self.routeJSON(teams: [Self.lab], generation: 2)
            let report = try await Self.provisioning(next, provider: provider, on: app).run()
            #expect(report.credentials == [.imported])
            #expect(!report.defaultSelected)
            #expect(report.eligibilityGrants == 0)
            #expect(try await InferencePlatformDefault.read(on: sql).revision == revision)
        }
    }

    @Test
    func routeChangesWithoutTheirNextGenerationAreRefused() async throws {
        try await Self.withApp { app in
            let provider = Provider()
            await #expect(throws: InferenceProvisioning.Failure.self) {
                try await Self.provisioning(Self.routeJSON(teams: [Self.lab], generation: 2), provider: provider, on: app).run()
            }
            _ = try await Self.provisioning(Self.routeJSON(teams: [Self.lab]), provider: provider, on: app).run()
            for route in [Self.routeJSON(teams: [Self.lab], model: "changed"), Self.routeJSON(teams: [Self.lab], generation: 3)] {
                await #expect(throws: InferenceProvisioning.Failure.self) {
                    try await Self.provisioning(route, provider: provider, on: app).run()
                }
            }
            #expect(provider.reads.withLock { $0 } == 1)
        }
    }

    @Test
    func withoutASourceOnlyTheRouteIsRegistered() async throws {
        try await Self.withApp { app in
            let provider = Provider()
            let report = try await Self.provisioning(Self.routeJSON(teams: [Self.lab]), provider: provider, on: app, source: false).run()
            #expect(report == .init(registrations: [.registered], credentials: [.noSource]))
            #expect(try await Self.strings("id", on: app, "SELECT id FROM integration_credentials").isEmpty)
            #expect(try await InferencePlatformDefault.read(on: try #require(app.db as? any SQLDatabase)).routeID == nil)
        }
    }

    @Test
    func anUnconfirmedWriteIsLeftToAnAdministrator() async throws {
        try await Self.withApp { app in
            let provider = Provider()
            provider.failingWrites.withLock { $0 = 1 }
            let route = Self.routeJSON(teams: [Self.lab])
            let first = try await Self.provisioning(route, provider: provider, on: app).run()
            #expect(first == .init(registrations: [.registered], credentials: [.unconfirmed]))
            let second = try await Self.provisioning(route, provider: provider, on: app).run()
            #expect(second == .init(registrations: [.unchanged], credentials: [.unconfirmed]))
            #expect(provider.reads.withLock { $0 } == 1)
            #expect(provider.writes.withLock { $0 } == 1)
        }
    }

    @Test
    func initialTeamsHaveTheIdentifiersThatOpenTofuDerives() throws {
        // tofu console: uuidv5("1b671a64-40d5-491e-99b0-da01ff1f3341", "Lab")
        #expect(InitialTeams.id(name: "Lab") == UUID(uuidString: "96e143f8-bcb0-5dea-9614-309f83667f04"))
        // RFC 9562 name-based UUID of www.example.com in the DNS namespace.
        let dns = try #require(UUID(uuidString: "6ba7b810-9dad-11d1-80b4-00c04fd430c8"))
        #expect(UUID.nameBased(namespace: dns, name: "www.example.com") == UUID(uuidString: "2ed6657d-e927-568b-95e1-2665a8aea6a2"))
    }

    @Test
    func theGoogleSourceReadsTheLatestVersion() async throws {
        let resource = try ManagedCredentialVault.Resource(projectNumber: 7, secretID: "gateway-key")
        let value = try await InferenceCredentialSource.latestVersion(of: resource) { method, url, body in
            #expect(method == .get)
            #expect(body == nil)
            #expect(url.absoluteString == "https://secretmanager.googleapis.com/v1/projects/7/secrets/gateway-key/versions/latest:access")
            let payload = Data(Self.key.utf8).base64EncodedString()
            return { .init(response: { Data(#"{"name":"projects/7/secrets/gateway-key/versions/3","payload":{"data":"\#(payload)"}}"#.utf8) }, cancel: {}) }
        }
        #expect(value == Data(Self.key.utf8))
        await #expect(throws: ManagedCredentialVault.Failure.self) {
            try await InferenceCredentialSource.latestVersion(of: resource) { _, _, _ in
                { .init(response: { Data(#"{"name":"projects/7/secrets/other/versions/3","payload":{"data":""}}"#.utf8) }, cancel: {}) }
            }
        }
    }
}
