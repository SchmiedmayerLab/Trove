// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit
import Synchronization
import Testing
@testable import TroveServer
import Vapor


/// Runs that stop partway, repeat or overlap keep one provider version, and a later run completes what is missing.
extension InferenceProvisioningTests {
    enum Interruption: CaseIterable, Sendable {
        /// The secret store wrote the key, but its response was lost.
        case lostResponse
        /// The operator Job was stopped when the secret store had answered, before the credential was activated.
        case stoppedBeforeActivation
    }

    /// Runs the provisioning with its first write interrupted.
    private static func interrupt(_ provisioning: InferenceProvisioning, by interruption: Interruption, store: SecretStore) async throws {
        switch interruption {
        case .lostResponse:
            store.lostResponses.withLock { $0 = 1 }
            #expect(try await provisioning.run().credentials == [.unconfirmed])
        case .stoppedBeforeActivation:
            store.beforeNextWriteAnswer.withLock {
                $0 = { withUnsafeCurrentTask { $0?.cancel() } }
            }
            let stopped = Task { try await provisioning.run() }
            await #expect(throws: CancellationError.self) { try await stopped.value }
        }
    }

    private static func versionStates(_ credential: UUID, on app: Application) async throws -> [String] {
        try await strings("state", on: app, """
            SELECT state FROM integration_credential_versions WHERE credential_id = \(bind: credential) ORDER BY state
            """)
    }

    @Test
    func aRunStoppedBeforeTheActivationIsCompletedByTheNextOne() async throws {
        try await Self.withApp { app in
            let store = SecretStore()
            let provider = Provider()
            try await Self.interrupt(
                try Self.provisioning(store, provider: provider, on: app), by: .stoppedBeforeActivation, store: store
            )
            let credential = InferenceProvisioning.credentialID(routeID: "gateway", generation: 1)
            #expect(try await Self.versionStates(credential, on: app) == ["confirmed"])

            let report = try await Self.provisioning(store, provider: provider, on: app).run()
            #expect(report == .init(
                registrations: [.unchanged], credentials: [.imported], assignments: 1, defaultSelected: true, eligibilityGrants: 1
            ))
            #expect(try await Self.versionStates(credential, on: app) == ["active"])
            #expect(store.versions.withLock { $0.count } == 1)
            #expect(provider.reads.withLock { $0 } == 1)
        }
    }

    @Test(arguments: Interruption.allCases)
    func aRevocationAfterAnInterruptedCarryRevokesTheNewCredential(_ interruption: Interruption) async throws {
        try await Self.withApp { app in
            let store = SecretStore()
            let provider = Provider()
            let first = try Self.provisioning(store, provider: provider, on: app)
            _ = try await first.run()
            try await Self.interrupt(
                try Self.provisioning(store, provider: provider, on: app, generation: 2), by: interruption, store: store
            )
            let administrator = try await Self.administrator(of: first)
            let credential = InferenceProvisioning.credentialID(routeID: "gateway", generation: 1)
            try await administrator.service.changePlatformCredential(
                .revoke(id: credential, expected: .init(active: try await Self.activeVersion(on: app, credential: credential), pending: nil)),
                route: try Self.generationOne(first),
                access: administrator.access
            )

            let report = try await Self.provisioning(store, provider: provider, on: app, generation: 2).run()
            #expect(report == .init(registrations: [.unchanged], credentials: [.previousRevoked]))
            let next = InferenceProvisioning.credentialID(routeID: "gateway", generation: 2)
            #expect(try await Self.strings("id", on: app, """
                SELECT id FROM integration_credentials WHERE id = \(bind: next) AND revocation_audit_id IS NOT NULL
                """).count == 1)
            #expect(try await Self.strings("id", on: app, """
                SELECT id FROM integration_credential_assignments WHERE credential_id = \(bind: next)
                """).isEmpty)
            #expect(provider.reads.withLock { $0 } == 1)
        }
    }

    @Test
    func aSourceWithoutAUsableKeyWritesNothingAndIsReadAgain() async throws {
        try await Self.withApp { app in
            let store = SecretStore()
            let credential = InferenceProvisioning.credentialID(routeID: "gateway", generation: 1)
            // An operator often stores a key with a trailing line break, which no provider key may contain.
            let unusable = Data((Self.key + "\n").utf8)
            let failure = await #expect(throws: ManagedInferenceCredentialStore.Failure.self) {
                try await Self.provisioning(generation: 1, on: app, vault: store.vault) { unusable }.run()
            }
            let refusal = try #require(failure)
            #expect(!String(reflecting: refusal).contains(Self.key))
            await #expect(throws: ManagedCredentialVault.Failure.unavailable) {
                try await Self.provisioning(generation: 1, on: app, vault: store.vault) { throw ManagedCredentialVault.Failure.unavailable }.run()
            }
            #expect(try await Self.versionStates(credential, on: app).isEmpty)
            #expect(store.versions.withLock { $0.isEmpty })

            let report = try await Self.provisioning(store, provider: Provider(), on: app).run()
            #expect(report.credentials == [.imported])
            #expect(report.assignments == 1)
            #expect(try await Self.versionStates(credential, on: app) == ["active"])
        }
    }

    @Test
    func aRunThatAnotherOneOvertakesWritesNoSecondVersion() async throws {
        try await Self.withApp { app in
            let store = SecretStore()
            let provider = Provider()
            let overtaken = try Self.provisioning(generation: 1, on: app, vault: store.vault) {
                #expect(try await Self.provisioning(store, provider: provider, on: app).run().credentials == [.imported])
                return Data(Self.key.utf8)
            }
            await #expect(throws: IntegrationCredentialRepository.Failure.unavailable) { try await overtaken.run() }
            let credential = InferenceProvisioning.credentialID(routeID: "gateway", generation: 1)
            #expect(try await Self.versionStates(credential, on: app) == ["active"])
            #expect(store.versions.withLock { $0.count } == 1)
            let report = try await Self.provisioning(store, provider: provider, on: app).run()
            #expect(report == .init(registrations: [.unchanged], credentials: [.kept]))
        }
    }

    @Test
    func aRunDuringAnotherOnesWriteRecoversTheSameVersion() async throws {
        try await Self.withApp { app in
            let store = SecretStore()
            let provider = Provider()
            store.beforeNextWriteAnswer.withLock {
                $0 = {
                    #expect(try await Self.provisioning(store, provider: provider, on: app).run().credentials == [.recovered])
                }
            }
            // The other run settled the write, so this one reports it as unconfirmed and changes nothing.
            let report = try await Self.provisioning(store, provider: provider, on: app).run()
            #expect(report == .init(registrations: [.registered], credentials: [.unconfirmed]))
            let credential = InferenceProvisioning.credentialID(routeID: "gateway", generation: 1)
            #expect(try await Self.versionStates(credential, on: app) == ["active"])
            #expect(store.versions.withLock { $0.count } == 1)
            #expect(provider.reads.withLock { $0 } == 1)
        }
    }

    @Test
    func aTeamThatIsCreatedLaterGetsTheCredentialAndTheDefault() async throws {
        try await Self.withApp { app in
            let provider = Provider()
            let route = Self.routeJSON(teams: [Self.lab, Self.absent])
            #expect(try await Self.provisioning(route, provider: provider, on: app).run().missingTeams == [Self.absent])
            try await Group(name: "Absent", icon: TeamSettings.defaultIcon, id: Self.absent).create(on: app.db)
            let report = try await Self.provisioning(route, provider: provider, on: app).run()
            #expect(report == .init(registrations: [.unchanged], credentials: [.kept], assignments: 1, eligibilityGrants: 1))
            #expect(provider.writes.withLock { $0 } == 1)
        }
    }
}
