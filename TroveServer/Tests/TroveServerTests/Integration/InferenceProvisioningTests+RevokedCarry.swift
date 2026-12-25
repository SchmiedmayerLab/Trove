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


/// Revoking a credential also revokes each credential that holds a key carried from it, whatever run stopped at whatever
/// point, and leaves credentials with a key of their own.
extension InferenceProvisioningTests {
    private static func reviewedRoute(_ provisioning: InferenceProvisioning) throws -> InferenceConnectionService.ReviewedCredentialRoute {
        let route = try #require(provisioning.routes.first)
        return .init(id: route.id, generation: route.generation, evidenceSHA256: route.evidenceSHA256)
    }

    private static func credential(of generation: Int64) -> UUID {
        InferenceProvisioning.credentialID(routeID: "gateway", generation: generation)
    }

    /// The first version of the credential in one of the states.
    private static func version(of credential: UUID, pending: Bool, on app: Application) async throws -> UUID? {
        let states: SQLQueryString = pending ? "'dispatching', 'uncertain', 'confirmed'" : "'active'"
        let ids = try await strings("id", on: app, """
            SELECT id FROM integration_credential_versions WHERE credential_id = \(bind: credential) AND state IN (\(states))
            """)
        return ids.first.flatMap { UUID(uuidString: $0) }
    }

    /// An administrator revokes the credential of the provisioning's route generation with the versions that it has now.
    private static func revokeCredential(of provisioning: InferenceProvisioning, on app: Application) async throws {
        let administrator = try await administrator(of: provisioning)
        let route = try reviewedRoute(provisioning)
        let credential = Self.credential(of: route.generation)
        let expected = IntegrationCredentialRepository.ReviewedVersions(
            active: try await version(of: credential, pending: false, on: app), pending: try await version(of: credential, pending: true, on: app)
        )
        try await administrator.service.changePlatformCredential(
            .revoke(id: credential, expected: expected), route: route, access: administrator.access
        )
    }

    /// An administrator replaces the active key of the provisioning's route generation with a different one.
    private static func replaceKey(of provisioning: InferenceProvisioning, on app: Application) async throws {
        let administrator = try await administrator(of: provisioning)
        let route = try reviewedRoute(provisioning)
        let credential = Self.credential(of: route.generation)
        let rotation = InferenceConnectionService.PlatformCredentialRotationRequest(
            route: route, credentialID: credential, versionID: UUID(), expectedVersionID: try await activeVersion(on: app, credential: credential)
        )
        _ = try await administrator.service.rotatePlatformCredential(
            rotation, credential: Data("synthetic-rotated-key".utf8), access: administrator.access
        )
    }

    /// The unrevoked credentials with an active version or one that a later run could activate.
    private static func usableCredentials(on app: Application) async throws -> [String] {
        try await strings("id", on: app, """
            SELECT credential.id FROM integration_credentials AS credential
            JOIN integration_credential_versions AS version ON version.credential_id = credential.id
            WHERE credential.revocation_audit_id IS NULL AND version.state IN ('active', 'dispatching', 'uncertain', 'confirmed')
            """)
            .map { $0.lowercased() }
    }

    private static func resolveLabCredential(of provisioning: InferenceProvisioning, on app: Application) async throws -> UUID {
        let route = try reviewedRoute(provisioning)
        let target = try route.target()
        let assignment = InferenceProvisioning.assignmentID(credentialID: credential(of: route.generation), groupID: lab)
        return try await app.db.transaction { transaction in
            try await IntegrationCredentialRepository.resolve(.platformAssignment(assignment), groupID: lab, target: target, on: transaction)
                .credentialID
        }
    }

    /// Generation 1 is complete, and the carry of generation 2 stopped after the provider write and before its activation.
    private static func stoppedCarry(
        _ store: SecretStore, provider: Provider, on app: Application
    ) async throws -> (first: InferenceProvisioning, second: InferenceProvisioning) {
        let first = try provisioning(store, provider: provider, on: app)
        _ = try await first.run()
        let second = try provisioning(store, provider: provider, on: app, generation: 2)
        try await interrupt(second, by: .stoppedBeforeActivation, store: store)
        return (first, second)
    }

    private static func activateStoppedCarry(_ provisioning: InferenceProvisioning, on app: Application) async throws {
        let credential = Self.credential(of: 2)
        let pending = try #require(try await Self.version(of: credential, pending: true, on: app))
        try await provisioning.service.activateConfirmedPlatformCredential(
            .init(route: try reviewedRoute(provisioning), credentialID: credential, versionID: pending, expectedVersionID: nil),
            access: provisioning.access
        )
    }

    /// The provisioning with a further route, whose key comes from the source.
    private static func withSecondRoute(
        _ provisioning: InferenceProvisioning, readCredential: @escaping InferenceProvisioning.ReadCredential
    ) throws -> InferenceProvisioning {
        let json = routeJSON(teams: [lab]).replacingOccurrences(of: #""id":"gateway""#, with: #""id":"second""#)
        let registration = try InferenceProvisioning.RouteRegistration(try #require(try configuration(json).routes.first))
        let gateway = try #require(provisioning.service.routes[Data("gateway".utf8)])
        var routes = provisioning.service.routes
        routes[Data(registration.id.utf8)] = InferenceConnectionService.Route(
            generation: registration.generation,
            revision: registration.revision,
            evidenceSHA256: registration.evidenceSHA256,
            platformTeams: gateway.platformTeams,
            platformCredentialVault: gateway.platformCredentialVault
        )
        return InferenceProvisioning(
            allowances: [],
            routes: provisioning.routes + [registration],
            service: InferenceConnectionService(
                database: provisioning.service.database, authorization: AuthorizationService(), routes: routes
            ),
            readCredential: readCredential,
            access: provisioning.access,
            longestWrite: provisioning.longestWrite
        )
    }

    @Test
    func aRevocationRevokesACarriedKeyWhoseRunStoppedAfterTheActivation() async throws {
        try await Self.withApp { app in
            let store = SecretStore()
            let (first, second) = try await Self.stoppedCarry(store, provider: Provider(), on: app)
            // The run died between the activation and its next step.
            try await Self.activateStoppedCarry(second, on: app)
            #expect(try await Self.versionStates(Self.credential(of: 2), on: app) == ["active"])

            try await Self.revokeCredential(of: first, on: app)
            #expect(try await Self.usableCredentials(on: app).isEmpty)
            #expect(try await second.run() == .init(registrations: [.unchanged], credentials: [.revoked]))
            #expect(try await Self.strings("id", on: app, """
                SELECT id FROM integration_credential_assignments WHERE credential_id = \(bind: Self.credential(of: 2))
                """).isEmpty)
        }
    }

    @Test
    func aRevocationRevokesEveryLaterGenerationOfTheKey() async throws {
        try await Self.withApp { app in
            let store = SecretStore()
            let provider = Provider()
            let first = try Self.provisioning(store, provider: provider, on: app)
            _ = try await first.run()
            for generation in [Int64(2), 3] {
                let next = try Self.provisioning(store, provider: provider, on: app, generation: generation)
                #expect(try await next.run().credentials == [.carried])
            }
            let third = try Self.provisioning(store, provider: provider, on: app, generation: 3)
            #expect(try await Self.resolveLabCredential(of: third, on: app) == Self.credential(of: 3))

            try await Self.revokeCredential(of: first, on: app)
            #expect(try await Self.usableCredentials(on: app).isEmpty)
            await #expect(throws: IntegrationCredentialRepository.Failure.unavailable) {
                try await Self.resolveLabCredential(of: third, on: app)
            }
            // Each revocation has its own audit event of the administrator.
            #expect(try await Self.auditActors(of: "integration.platform.credential.revoked", on: app)
                == Array(repeating: TeamFixtures.platformAdministrator, count: 3))
            #expect(try await third.run().credentials == [.revoked])
            let fourth = try Self.provisioning(store, provider: provider, on: app, generation: 4)
            #expect(try await fourth.run().credentials == [.previousRevoked])
            #expect(store.versions.withLock { $0.count } == 3)
            #expect(provider.reads.withLock { $0 } == 1)
        }
    }

    @Test
    func aRevocationThatFailsAtALaterGenerationChangesNothing() async throws {
        try await Self.withApp { app in
            let store = SecretStore()
            let provider = Provider()
            let first = try Self.provisioning(store, provider: provider, on: app)
            _ = try await first.run()
            for generation in [Int64(2), 3] {
                _ = try await Self.provisioning(store, provider: provider, on: app, generation: generation).run()
            }
            let revocation = "integration.platform.credential.revoked"
            // The first two generations are revoked before the audit event of the third is refused.
            try await Self.refusingAudits(of: revocation, target: Self.credential(of: 3), on: app) {
                await #expect(throws: (any Error).self) { try await Self.revokeCredential(of: first, on: app) }
            }
            #expect(try await Self.usableCredentials(on: app).count == 3)
            #expect(try await Self.auditActors(of: revocation, on: app).isEmpty)

            try await Self.revokeCredential(of: first, on: app)
            #expect(try await Self.usableCredentials(on: app).isEmpty)
            #expect(try await Self.auditActors(of: revocation, on: app).count == 3)
        }
    }

    @Test(arguments: ["inference.platform.default.changed", "inference.platform.default.eligibility.changed"])
    func aResumedRunSelectsAndGrantsNothingForACredentialRevokedMeanwhile(_ refused: String) async throws {
        try await Self.withApp { app in
            let first = try Self.provisioning(SecretStore(), provider: Provider(), on: app)
            // The run stops after the assignment, before it selects the default or before it grants the team the default.
            try await Self.stop(first, before: refused, on: app)
            let settings = try #require(app.db as? any SQLDatabase)
            let selected = try await InferencePlatformDefault.read(on: settings)
            #expect((selected.routeID == nil) == (refused == "inference.platform.default.changed"))

            // The resumed run keeps the credential, which is revoked while the run provisions the next route.
            let resumed = try Self.withSecondRoute(first) {
                try await Self.revokeCredential(of: first, on: app)
                return Data(Self.key.utf8)
            }
            await #expect(throws: IntegrationCredentialRepository.Failure.unavailable) { try await resumed.run() }
            #expect(try await InferencePlatformDefault.read(on: settings).revision == selected.revision)
            #expect(try await Self.grantedTeams(on: app).isEmpty)
            #expect(try await first.run() == .init(registrations: [.unchanged], credentials: [.revoked]))
        }
    }

    @Test
    func anAssignedCarryIsNeverUsableWhenItsRecoveryIsInterruptedAndTheKeyRevoked() async throws {
        try await Self.withApp { app in
            let store = SecretStore()
            let provider = Provider()
            let first = try Self.provisioning(store, provider: provider, on: app)
            _ = try await first.run()
            let second = try Self.provisioning(store, provider: provider, on: app, generation: 2)
            try await Self.interrupt(second, by: .lostResponse, store: store)
            // An administrator assigns the credential while its first version is pending.
            let credential = Self.credential(of: 2)
            let assignment = IntegrationCredentialRepository.Assignment(
                id: InferenceProvisioning.assignmentID(credentialID: credential, groupID: Self.lab), credentialID: credential, groupID: Self.lab
            )
            let administrator = try await Self.administrator(of: second)
            try await administrator.service.changePlatformCredential(
                .assign(assignment), route: try Self.reviewedRoute(second), access: administrator.access
            )

            // The first recovery is stopped, and the key is revoked during the second one, before it activates the version.
            store.beforeNextReadAnswer.withLock {
                $0 = { withUnsafeCurrentTask { $0?.cancel() } }
            }
            let stopped = Task { try await second.run() }
            await #expect(throws: CancellationError.self) { try await stopped.value }
            store.beforeNextReadAnswer.withLock {
                $0 = { try await Self.revokeCredential(of: first, on: app) }
            }
            #expect(try await second.run().credentials == [.revoked])

            #expect(try await Self.versionStates(credential, on: app) == ["uncertain"])
            #expect(try await Self.usableCredentials(on: app).isEmpty)
            await #expect(throws: IntegrationCredentialRepository.Failure.unavailable) {
                try await Self.resolveLabCredential(of: second, on: app)
            }
            #expect(try await second.run() == .init(registrations: [.unchanged], credentials: [.revoked]))
        }
    }

    @Test
    func aRevocationDuringTheProviderWriteRefusesTheActivation() async throws {
        try await Self.withApp { app in
            let store = SecretStore()
            let provider = Provider()
            let first = try Self.provisioning(store, provider: provider, on: app)
            _ = try await first.run()
            store.beforeNextWriteAnswer.withLock {
                $0 = { try await Self.revokeCredential(of: first, on: app) }
            }
            let second = try Self.provisioning(store, provider: provider, on: app, generation: 2)
            #expect(try await second.run() == .init(registrations: [.advanced], credentials: [.revoked]))
            #expect(try await Self.versionStates(Self.credential(of: 2), on: app) == ["confirmed"])
            #expect(try await Self.usableCredentials(on: app).isEmpty)
        }
    }
}


/// The order of a revocation and an activation, which PostgreSQL's row locks decide.
extension InferenceProvisioningTests {
    @Test(.enabled(if: Environment.get("TROVE_TEST_POSTGRES_PORT") != nil, "Requires PostgreSQL row locks"))
    func anActivationWaitsForAnOpenRevocationAndIsRefused() async throws {
        try await Self.withApp { app in
            let (first, second) = try await Self.stoppedCarry(SecretStore(), provider: Provider(), on: app)
            let credential = Self.credential(of: 1)
            let active = try await Self.activeVersion(on: app, credential: credential)
            let target = try Self.reviewedRoute(first).target()
            let access = first.access
            let activation = try await app.db.transaction { transaction in
                try await IntegrationCredentialRepository.revokePlatformCredential(
                    id: credential, target: target, expected: .init(active: active, pending: nil), on: transaction
                ) {
                    { try access.currentActor() }
                }
                let activation = Task { try await Self.activateStoppedCarry(second, on: app) }
                try await PlatformRotationLockWait.expectBlockedActivation(on: try #require(transaction as? any SQLDatabase))
                return activation
            }
            await #expect(throws: IntegrationCredentialRepository.Failure.unavailable) { try await activation.value }
            #expect(try await Self.usableCredentials(on: app).isEmpty)
        }
    }

    @Test(.enabled(if: Environment.get("TROVE_TEST_POSTGRES_PORT") != nil, "Requires PostgreSQL row locks"))
    func anActivationLocksTheCredentialThatItsKeyCameFrom() async throws {
        try await Self.withApp { app in
            let (first, second) = try await Self.stoppedCarry(SecretStore(), provider: Provider(), on: app)
            let target = try Self.reviewedRoute(first).target()
            let activation = try await app.db.transaction { transaction in
                let sql = try await IntegrationCredentialRepository.lockPlatformCredential(Self.credential(of: 1), target: target, on: transaction)
                let activation = Task { try await Self.activateStoppedCarry(second, on: app) }
                try await PlatformRotationLockWait.expectBlockedActivation(on: sql)
                return activation
            }
            try await activation.value
            #expect(try await Self.versionStates(Self.credential(of: 2), on: app) == ["active"])
        }
    }

    @Test(.enabled(if: Environment.get("TROVE_TEST_POSTGRES_PORT") != nil, "Requires independent PostgreSQL transactions"))
    func aRevocationDuringAResumedRunLeavesNoUsableCopyInAnyOrder() async throws {
        try await Self.withApp { app in
            let (first, second) = try await Self.stoppedCarry(SecretStore(), provider: Provider(), on: app)
            let resumed = Task { try await second.run() }
            try await Self.revokeCredential(of: first, on: app)
            // The run completes, reports the revocation or is refused, depending on the step that the revocation reached.
            switch await resumed.result {
            case let .success(report):
                #expect([[.recovered], [.revoked]].contains(report.credentials))
            case let .failure(error):
                #expect(error as? IntegrationCredentialRepository.Failure == .unavailable)
            }
            #expect(try await Self.usableCredentials(on: app).isEmpty)
            #expect(try await second.run().credentials == [.revoked])
        }
    }
}


extension InferenceProvisioningTests {
    @Test
    func anImportedKeyStaysWhenAnEarlierCredentialIsRevoked() async throws {
        try await Self.withApp { app in
            let store = SecretStore()
            let provider = Provider()
            let first = try Self.provisioning(store, provider: provider, on: app)
            try await Self.interrupt(first, by: .lostResponse, store: store)
            let second = try Self.provisioning(store, provider: provider, on: app, generation: 2)
            #expect(try await second.run().credentials == [.imported])

            try await Self.revokeCredential(of: first, on: app)
            #expect(try await Self.usableCredentials(on: app) == [Self.credential(of: 2).uuidString.lowercased()])
            #expect(try await second.run() == .init(registrations: [.unchanged], credentials: [.kept]))
            #expect(try await Self.resolveLabCredential(of: second, on: app) == Self.credential(of: 2))
        }
    }

    @Test
    func aKeyThatAnAdministratorRotatedAfterTheCarryStays() async throws {
        try await Self.withApp { app in
            let store = SecretStore()
            let provider = Provider()
            let first = try Self.provisioning(store, provider: provider, on: app)
            _ = try await first.run()
            let second = try Self.provisioning(store, provider: provider, on: app, generation: 2)
            #expect(try await second.run().credentials == [.carried])
            try await Self.replaceKey(of: second, on: app)

            try await Self.revokeCredential(of: first, on: app)
            #expect(try await Self.usableCredentials(on: app) == [Self.credential(of: 2).uuidString.lowercased()])
            #expect(try await second.run().credentials == [.kept])
        }
    }

    @Test
    func aRefusedCarryKeepsAKeyThatReplacedTheCarriedOne() async throws {
        try await Self.withApp { app in
            let store = SecretStore()
            let provider = Provider()
            let first = try Self.provisioning(store, provider: provider, on: app)
            _ = try await first.run()
            let second = try Self.provisioning(store, provider: provider, on: app, generation: 2)
            // While the run reads the key, another one carries it and stops, and an administrator replaces and revokes it.
            store.beforeNextReadAnswer.withLock {
                $0 = {
                    try await Self.stop(second, before: "integration.credential.assigned", on: app)
                    try await Self.replaceKey(of: second, on: app)
                    try await Self.revokeCredential(of: first, on: app)
                }
            }
            #expect(try await second.run() == .init(
                registrations: [.advanced], credentials: [.kept], assignments: 1, defaultSelected: true, eligibilityGrants: 1
            ))
            #expect(try await Self.usableCredentials(on: app) == [Self.credential(of: 2).uuidString.lowercased()])
            #expect(try await Self.resolveLabCredential(of: second, on: app) == Self.credential(of: 2))
        }
    }

    @Test
    func anInterruptedKeyOfAnAdministratorStaysAfterARefusedCarry() async throws {
        try await Self.withApp { app in
            let store = SecretStore()
            let provider = Provider()
            let first = try Self.provisioning(store, provider: provider, on: app)
            _ = try await first.run()
            let second = try Self.provisioning(store, provider: provider, on: app, generation: 2)
            store.refusesNextWrite.withLock { $0 = true }
            #expect(try await second.run().credentials == [.refused("ThrottlingException")])
            // An administrator writes a different key, and the request stops before the activation.
            let administrator = try await Self.administrator(of: second)
            let rotation = InferenceConnectionService.PlatformCredentialRotationRequest(
                route: try Self.reviewedRoute(second), credentialID: Self.credential(of: 2), versionID: UUID(), expectedVersionID: nil
            )
            store.beforeNextWriteAnswer.withLock {
                $0 = { withUnsafeCurrentTask { $0?.cancel() } }
            }
            let stopped = Task {
                try await administrator.service.rotatePlatformCredential(
                    rotation, credential: Data("synthetic-other-key".utf8), access: administrator.access
                )
            }
            await #expect(throws: CancellationError.self) { try await stopped.value }

            try await Self.revokeCredential(of: first, on: app)
            let report = try await second.run()
            #expect(report.credentials == [.recovered])
            #expect(report.assignments == 1)
            #expect(try await Self.usableCredentials(on: app) == [Self.credential(of: 2).uuidString.lowercased()])
        }
    }
}
