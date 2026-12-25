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
    static func interrupt(_ provisioning: InferenceProvisioning, by interruption: Interruption, store: SecretStore) async throws {
        switch interruption {
        case .lostResponse:
            store.lostResponses.withLock { $0 = 1 }
            let report = try await provisioning.run()
            #expect(report.credentials == [.unconfirmed])
        case .stoppedBeforeActivation:
            store.beforeNextWriteAnswer.withLock {
                $0 = { withUnsafeCurrentTask { $0?.cancel() } }
            }
            let stopped = Task { try await provisioning.run() }
            await #expect(throws: CancellationError.self) { try await stopped.value }
        }
    }

    static func versionStates(_ credential: UUID, on app: Application) async throws -> [String] {
        try await strings("state", on: app, """
            SELECT state FROM integration_credential_versions WHERE credential_id = \(bind: credential) ORDER BY state
            """)
    }

    /// Refuses each audit event of the action, of any target or only the given one, while the body runs.
    static func refusingAudits(
        of action: String, target: UUID?, on app: Application, _ body: @Sendable () async throws -> Void
    ) async throws {
        let sql = try #require(app.db as? any SQLDatabase)
        let postgres = sql.dialect.name == "postgresql"
        var condition: SQLQueryString = "NEW.action = \(literal: action)"
        if let target {
            condition = "\(condition) AND lower(CAST(NEW.target_id AS TEXT)) = \(literal: target.uuidString.lowercased())"
        }
        let refusal: SQLQueryString = postgres
            ? "EXECUTE FUNCTION trove_reject_audit_mutation()"
            : "BEGIN SELECT RAISE(ABORT, 'Synthetic audit failure'); END"
        try await sql.raw("""
            CREATE TRIGGER refuse_provisioning_audit BEFORE INSERT ON audit_events FOR EACH ROW WHEN (\(condition)) \(refusal)
            """)
            .run()
        try await body()
        let table: SQLQueryString = postgres ? "ON audit_events" : ""
        try await sql.raw("DROP TRIGGER refuse_provisioning_audit \(table)").run()
    }

    /// Runs the provisioning, which stops because the audit event of the action is refused.
    static func stop(_ provisioning: InferenceProvisioning, before action: String, on app: Application) async throws {
        try await refusingAudits(of: action, target: nil, on: app) {
            await #expect(throws: (any Error).self) { try await provisioning.run() }
        }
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
            let states = try await Self.versionStates(credential, on: app)
            #expect(states == ["confirmed"])

            let report = try await Self.provisioning(store, provider: provider, on: app).run()
            #expect(report == .init(
                registrations: [.unchanged], credentials: [.recovered], assignments: 1, defaultSelected: true, eligibilityGrants: 1
            ))
            let settled = try await Self.versionStates(credential, on: app)
            #expect(settled == ["active"])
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
            #expect(report == .init(registrations: [.unchanged], credentials: [.revoked]))
            let next = InferenceProvisioning.credentialID(routeID: "gateway", generation: 2)
            let identifiers = try await Self.strings("id", on: app, """
                SELECT id FROM integration_credentials WHERE id = \(bind: next) AND revocation_audit_id IS NOT NULL
                """)
            #expect(identifiers.count == 1)
            let found = try await Self.strings("id", on: app, """
                SELECT id FROM integration_credential_assignments WHERE credential_id = \(bind: next)
                """)
            #expect(found.isEmpty)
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
            let states = try await Self.versionStates(credential, on: app)
            #expect(states.isEmpty)
            #expect(store.versions.withLock { $0.isEmpty })

            let report = try await Self.provisioning(store, provider: Provider(), on: app).run()
            #expect(report.credentials == [.imported])
            #expect(report.assignments == 1)
            let settled = try await Self.versionStates(credential, on: app)
            #expect(settled == ["active"])
        }
    }

    @Test
    func aRunThatAnotherOneOvertakesWritesNoSecondVersion() async throws {
        try await Self.withApp { app in
            let store = SecretStore()
            let provider = Provider()
            let overtaken = try Self.provisioning(generation: 1, on: app, vault: store.vault) {
                let other = try await Self.provisioning(store, provider: provider, on: app).run()
                #expect(other.credentials == [.imported])
                return Data(Self.key.utf8)
            }
            let overtakenReport = try await overtaken.run()
            #expect(overtakenReport == .init(registrations: [.registered], credentials: [.kept]))
            let credential = InferenceProvisioning.credentialID(routeID: "gateway", generation: 1)
            let states = try await Self.versionStates(credential, on: app)
            #expect(states == ["active"])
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
                    let other = try await Self.provisioning(store, provider: provider, on: app).run()
                    #expect(other.credentials == [.recovered])
                }
            }
            // The other run settled the write, so this one finds the credential complete.
            let report = try await Self.provisioning(store, provider: provider, on: app).run()
            #expect(report == .init(registrations: [.registered], credentials: [.kept]))
            let credential = InferenceProvisioning.credentialID(routeID: "gateway", generation: 1)
            let states = try await Self.versionStates(credential, on: app)
            #expect(states == ["active"])
            #expect(store.versions.withLock { $0.count } == 1)
            #expect(provider.reads.withLock { $0 } == 1)
        }
    }

    @Test(arguments: [
        ("integration.platform.credential.activated", "confirmed", InferenceProvisioning.Credential.recovered),
        ("integration.credential.assigned", "active", InferenceProvisioning.Credential.kept)
    ])
    func aRunCompletesItsWriteThatAnotherOneConfirmedAndLeft(
        stop: String, state: String, outcome: InferenceProvisioning.Credential
    ) async throws {
        try await Self.withApp { app in
            let store = SecretStore()
            let provider = Provider()
            let credential = InferenceProvisioning.credentialID(routeID: "gateway", generation: 1)
            store.beforeNextWriteAnswer.withLock {
                $0 = {
                    try await Self.stop(try Self.provisioning(store, provider: provider, on: app), before: stop, on: app)
                    let states = try await Self.versionStates(credential, on: app)
                    #expect(states == [state])
                }
            }
            let report = try await Self.provisioning(store, provider: provider, on: app).run()
            #expect(report == .init(
                registrations: [.registered], credentials: [outcome], assignments: 1, defaultSelected: true, eligibilityGrants: 1
            ))
            let settled = try await Self.versionStates(credential, on: app)
            #expect(settled == ["active"])
            #expect(store.versions.withLock { $0.count } == 1)
            #expect(provider.reads.withLock { $0 } == 1)
        }
    }

    @Test
    func aLookupThatFoundNothingFollowsAWriteThatWasCompletedMeanwhile() async throws {
        try await Self.withApp { app in
            let store = SecretStore()
            let provider = Provider()
            try await Self.interrupt(try Self.provisioning(store, provider: provider, on: app), by: .lostResponse, store: store)
            // The store has no version when it looks, and another run completes the write before the answer arrives.
            let written = store.versions.withLock { versions in
                defer { versions.removeAll() }
                return versions
            }
            store.beforeNextLocateAnswer.withLock {
                $0 = {
                    store.versions.withLock { $0 = written }
                    try await Self.stop(
                        try Self.provisioning(store, provider: provider, on: app), before: "integration.credential.assigned", on: app
                    )
                }
            }
            let report = try await Self.provisioning(store, provider: provider, on: app).run()
            #expect(report == .init(
                registrations: [.unchanged], credentials: [.kept], assignments: 1, defaultSelected: true, eligibilityGrants: 1
            ))
            #expect(provider.reads.withLock { $0 } == 1)
        }
    }

    @Test
    func aVersionThatIsStoredAfterTheFirstLookupIsRecovered() async throws {
        try await Self.withApp { app in
            let store = SecretStore()
            let provider = Provider()
            try await Self.interrupt(try Self.provisioning(store, provider: provider, on: app), by: .lostResponse, store: store)
            let written = store.versions.withLock { versions in
                defer { versions.removeAll() }
                return versions
            }
            // The run that reserved the write stores the version after the store looked, and stops before it confirms it.
            store.beforeNextLocateAnswer.withLock {
                $0 = { store.versions.withLock { $0 = written } }
            }
            let report = try await Self.provisioning(store, provider: provider, on: app).run()
            #expect(report == .init(
                registrations: [.unchanged], credentials: [.recovered], assignments: 1, defaultSelected: true, eligibilityGrants: 1
            ))
            #expect(store.locates.withLock { $0 } == 2)
            #expect(store.versions.withLock { $0 } == written)
            #expect(provider.reads.withLock { $0 } == 1)
        }
    }

    @Test
    func aWriteThatReplacedTheOneLookedForIsRecovered() async throws {
        try await Self.withApp { app in
            let store = SecretStore()
            let provider = Provider()
            let writer = try Self.provisioning(store, provider: provider, on: app)
            let reserved = AsyncStream<Void>.makeStream()
            let release = AsyncStream<Void>.makeStream()
            store.refusesNextWrite.withLock { $0 = true }
            store.beforeNextWriteAnswer.withLock {
                $0 = {
                    reserved.continuation.finish()
                    for await _ in release.stream {}
                }
            }
            let refused = Task {
                defer { reserved.continuation.finish() }
                return try await writer.run()
            }
            for await _ in reserved.stream {}
            // During the lookup of the first write, the store refuses that write, and another run's write loses its response.
            store.beforeNextLocateAnswer.withLock {
                $0 = {
                    release.continuation.finish()
                    let refusal = try await refused.value
                    #expect(refusal.credentials == [.refused("ThrottlingException")])
                    try await Self.interrupt(try Self.provisioning(store, provider: provider, on: app), by: .lostResponse, store: store)
                }
            }
            let report = try await Self.provisioning(store, provider: provider, on: app).run()
            #expect(report == .init(
                registrations: [.unchanged], credentials: [.recovered], assignments: 1, defaultSelected: true, eligibilityGrants: 1
            ))
            let credential = InferenceProvisioning.credentialID(routeID: "gateway", generation: 1)
            let states = try await Self.versionStates(credential, on: app)
            #expect(states == ["aborted", "active"])
            #expect(store.locates.withLock { $0 } == 2)
            #expect(store.versions.withLock { $0.count } == 1)
            #expect(provider.reads.withLock { $0 } == 2)
        }
    }

    @Test
    func aTeamThatIsCreatedLaterGetsTheCredentialAndTheDefault() async throws {
        try await Self.withApp { app in
            let provider = Provider()
            let route = Self.routeJSON(teams: [Self.lab, Self.absent])
            let first = try await Self.provisioning(route, provider: provider, on: app).run()
            #expect(first.missingTeams == [Self.absent])
            try await Group(name: "Absent", icon: TeamSettings.defaultIcon, id: Self.absent).create(on: app.db)
            let report = try await Self.provisioning(route, provider: provider, on: app).run()
            #expect(report == .init(registrations: [.unchanged], credentials: [.kept], assignments: 1, eligibilityGrants: 1))
            #expect(provider.writes.withLock { $0 } == 1)
        }
    }
}
