// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit
import Testing
@testable import TroveServer


extension RecoveryGateTests {
    /// Disconnected fixture rows carry no usable provider credentials; only native ownership is under test.
    private static func fixtureConnectionScope(
        registration: UUID,
        participant: UUID,
        source: UUID,
        on sql: any SQLDatabase
    ) async throws -> RecoveryScopeID {
        let id = UUID()
        let now = Date()
        try await sql.raw("""
            INSERT INTO public.provider_connections (id, participant_id, registration_id, source_id, account_pseudonym,
                generation, credential_version, account_envelope, dormant_until, status, refresh_state, created_at, next_attempt)
            VALUES (\(bind: id), \(bind: participant), \(bind: registration), \(bind: source), \(bind: UUID()),
                1, 1, 'synthetic-disconnected', \(bind: now), 'disconnected', 'ready', \(bind: now), \(bind: now))
            """)
            .run()
        return .providerConnection(registration: registration, participant: participant, source: source, connection: id)
    }

    private static func otherProviderRegistration() throws -> ProviderRegistration {
        .init(
            id: UUID(),
            provider: .oura,
            displayName: "Synthetic Oura",
            controller: "test-controller",
            region: "test-region",
            clientID: "synthetic-client",
            redirects: [.init(id: "native", uri: try #require(URL(string: "https://example.test/oauth/callback")))],
            scopes: ["personal", "daily"],
            sourceTokens: ["vO2_max"],
            supportsPKCE: true
        )
    }

    @Test
    func providerConnectionScopesHaveExactIndependentAncestors() throws {
        let registration = UUID()
        let participant = UUID()
        let source = UUID()
        let id = UUID()
        let connection = RecoveryScopeID.providerConnection(registration: registration, participant: participant, source: source, connection: id)
        let sibling = RecoveryScopeID.providerConnection(registration: registration, participant: participant, source: source, connection: UUID())
        let scopes = try RecoveryGateScopes(write: [connection, sibling])
        #expect(scopes.read == [.providerRegistration(registration), .participant(participant), .source(participant: participant, source: source)])
        #expect(scopes.write == [connection, sibling])
        #expect(try RecoveryGateScopes(json: scopes.json) == scopes)
        #expect(try RecoveryGateScopes(journal: scopes.journal) == scopes)

        let conflicting = RecoveryScopeID.providerConnection(registration: UUID(), participant: participant, source: source, connection: id)
        #expect(connection.lockIdentity == conflicting.lockIdentity)
        #expect(throws: RecoveryGateError.invalid) { try RecoveryGateScopes(read: [connection, conflicting]) }
    }

    @Test
    func providerScopeAdmissionRequiresNativeRegistrationAndSourceOwnership() async throws {
        try await TestApp.withApp { app, _ in
            let prepared = try await ProviderIngestionFixture.prepare(on: app, authorization: ProviderFixture.Authorization())
            let gates = try Fixture().repository(for: app)
            try await gates.transition(.bootstrap)
            try await gates.transition(.activate)
            let other = try ProviderFixture.registration()
            try await ProviderRegistrationStore(database: app.db).configure(
                other, approved: true, audit: ClinicalEventStoreTests.researcher.auditContext
            )
            let sql = try #require(app.db as? any SQLDatabase)
            let id = prepared.connection.id
            let row = try #require(try await sql.raw("SELECT participant_id FROM public.provider_connections WHERE id = \(bind: id)").first())
            let participant = try row.decode(column: "participant_id", as: UUID.self)
            let registration = prepared.connection.registrationID
            let source = prepared.connection.sourceID
            let native = RecoveryScopeID.providerConnection(registration: registration, participant: participant, source: source, connection: id)
            let wrong = RecoveryScopeID.providerConnection(registration: other.id, participant: participant, source: source, connection: id)
            await #expect(throws: RecoveryGateError.invalid) {
                try await gates.effect(RecoveryGateScopes(write: [wrong])) { _ in
                    Issue.record("Contradictory provider ownership must not admit an effect")
                }
            }
            try await gates.effect(RecoveryGateScopes(write: [native])) { _ in }
            try await gates.effect(RecoveryGateScopes(write: [.providerRegistration(other.id)])) { _ in }
            let missing = RecoveryScopeID.providerConnection(registration: registration, participant: participant, source: source, connection: UUID())
            await #expect(throws: RecoveryGateError.missingTarget) {
                try await gates.effect(RecoveryGateScopes(write: [missing])) { _ in
                    Issue.record("Missing provider connection must not admit an effect")
                }
            }
        }
    }

    @Test
    func providerScopeRequiresTheNativeSourceKindAndRepository() async throws {
        try await TestApp.withApp { app, _ in
            let prepared = try await ProviderIngestionFixture.prepare(on: app, authorization: ProviderFixture.Authorization())
            let participantSource = try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                try await SourceBindingFixture.unprovisioned(on: app.db)
            }
            let participant = participantSource.participantID
            let sameProvider = try ProviderFixture.registration()
            let otherProvider = try Self.otherProviderRegistration()
            for registration in [sameProvider, otherProvider] {
                try await ProviderRegistrationStore(database: app.db).configure(
                    registration, approved: true, audit: ClinicalEventStoreTests.researcher.auditContext
                )
            }
            let sql = try #require(app.db as? any SQLDatabase)
            let shared = try await Self.fixtureConnectionScope(
                registration: sameProvider.id, participant: participant, source: prepared.connection.sourceID, on: sql
            )
            let wrongKind = try await Self.fixtureConnectionScope(
                registration: sameProvider.id, participant: participant, source: participantSource.id, on: sql
            )
            let wrongProvider = try await Self.fixtureConnectionScope(
                registration: otherProvider.id, participant: participant, source: prepared.connection.sourceID, on: sql
            )
            let gates = try Fixture().repository(for: app)
            try await gates.transition(.bootstrap)
            try await gates.transition(.activate)
            try await gates.effect(RecoveryGateScopes(read: [shared])) { _ in }
            for scope in [wrongKind, wrongProvider] {
                await #expect(throws: RecoveryGateError.invalid) {
                    try await gates.effect(RecoveryGateScopes(read: [scope])) { _ in
                        Issue.record("Incompatible source ownership must not admit an effect")
                    }
                }
            }
        }
    }
}
