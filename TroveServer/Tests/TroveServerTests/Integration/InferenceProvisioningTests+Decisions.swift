// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit
import Testing
@testable import TroveServer
import Vapor


/// The latest decision of an administrator decides, a credential that never held a key is skipped, and a change of the
/// previous credential while its key is carried over is followed.
extension InferenceProvisioningTests {
    @Test
    func accessThatAnAdministratorRestoredStaysInLaterGenerations() async throws {
        try await Self.withApp { app in
            let provider = Provider()
            let first = try Self.provisioning(Self.routeJSON(teams: [Self.lab, Self.sleep]), provider: provider, on: app)
            _ = try await first.run()
            let administrator = try await Self.administrator(of: first)
            let route = try Self.generationOne(first)
            let credential = InferenceProvisioning.credentialID(routeID: "gateway", generation: 1)
            let revoked = IntegrationCredentialRepository.Assignment(
                id: InferenceProvisioning.assignmentID(credentialID: credential, groupID: Self.lab), credentialID: credential, groupID: Self.lab
            )
            try await administrator.service.changePlatformCredential(.revokeAssignment(revoked), route: route, access: administrator.access)
            let restored = IntegrationCredentialRepository.Assignment(id: UUID(), credentialID: credential, groupID: Self.lab)
            try await administrator.service.changePlatformCredential(.assign(restored), route: route, access: administrator.access)
            let selection = try await InferencePlatformDefault.read(on: try #require(app.db as? any SQLDatabase))
            for (sequence, eligible) in [(Int64(1), false), (2, true)] {
                _ = try await administrator.service.setPlatformDefaultEligibility(
                    .init(groupID: Self.sleep, defaultRevision: selection.revision, expectedSequence: sequence, eligible: eligible),
                    access: administrator.access
                )
            }
            let report = try await Self.provisioning(Self.routeJSON(teams: [Self.lab, Self.sleep], generation: 2), provider: provider, on: app).run()
            #expect(report.credentials == [.carried])
            #expect(report.assignments == 2)
            #expect(report.eligibilityGrants == 2)
        }
    }

    @Test
    func aGenerationWithoutAKeyIsSkippedWhenTheNextOneCarriesOver() async throws {
        try await Self.withApp { app in
            let provider = Provider()
            let first = try Self.provisioning(Self.routeJSON(teams: [Self.lab]), provider: provider, on: app)
            _ = try await first.run()
            let administrator = try await Self.administrator(of: first)
            let credential = InferenceProvisioning.credentialID(routeID: "gateway", generation: 1)
            let rotation = InferenceConnectionService.PlatformCredentialRotationRequest(
                route: try Self.generationOne(first),
                credentialID: credential,
                versionID: UUID(),
                expectedVersionID: try await Self.activeVersion(on: app, credential: credential)
            )
            _ = try await administrator.service.rotatePlatformCredential(
                rotation, credential: Data("synthetic-rotated-key".utf8), access: administrator.access
            )
            provider.refusals.withLock { $0 = ["ThrottlingException"] }
            let second = try await Self.provisioning(Self.routeJSON(teams: [Self.lab], generation: 2), provider: provider, on: app).run()
            #expect(second.credentials == [.refused("ThrottlingException")])
            let third = try await Self.provisioning(Self.routeJSON(teams: [Self.lab], generation: 3), provider: provider, on: app).run()
            // Generation 2 held no key, so generation 3 carries the administrator's key of generation 1, as generation 2 tried.
            #expect(third.credentials == [.carried])
            #expect(provider.reads.withLock { $0 } == 1)
            #expect(provider.vaultReads.withLock { $0 } == [2, 2])
        }
    }

    @Test
    func revokingACredentialThatNeverHeldAKeyRevokesNoKey() async throws {
        try await Self.withApp { app in
            let provider = Provider()
            provider.failingWrites.withLock { $0 = 1 }
            let first = try Self.provisioning(Self.routeJSON(teams: [Self.lab]), provider: provider, on: app)
            let report = try await first.run()
            #expect(report.credentials == [.unconfirmed])
            let administrator = try await Self.administrator(of: first)
            let credential = InferenceProvisioning.credentialID(routeID: "gateway", generation: 1)
            let versions = try await Self.strings("id", on: app, """
                SELECT id FROM integration_credential_versions WHERE credential_id = \(bind: credential)
                """)
            let version = try #require(versions.first)
            let pending = try #require(UUID(uuidString: version))
            try await administrator.service.changePlatformCredential(
                .revoke(id: credential, expected: .init(active: nil, pending: pending)),
                route: try Self.generationOne(first),
                access: administrator.access
            )
            let second = try await Self.provisioning(Self.routeJSON(teams: [Self.lab], generation: 2), provider: provider, on: app).run()
            #expect(second.credentials == [.imported])
            #expect(provider.reads.withLock { $0 } == 2)
        }
    }

    @Test
    func aRevocationDuringTheCarryWritesNoCopyOfTheKey() async throws {
        try await Self.withApp { app in
            let provider = Provider()
            let first = try Self.provisioning(Self.routeJSON(teams: [Self.lab]), provider: provider, on: app)
            _ = try await first.run()
            let administrator = try await Self.administrator(of: first)
            let credential = InferenceProvisioning.credentialID(routeID: "gateway", generation: 1)
            let active = try await Self.activeVersion(on: app, credential: credential)
            let route = try Self.generationOne(first)
            provider.beforeNextReadAnswer.withLock {
                $0 = {
                    try await administrator.service.changePlatformCredential(
                        .revoke(id: credential, expected: .init(active: active, pending: nil)), route: route, access: administrator.access
                    )
                }
            }
            let report = try await Self.provisioning(Self.routeJSON(teams: [Self.lab], generation: 2), provider: provider, on: app).run()
            #expect(report.credentials == [.previousRevoked])
            let next = InferenceProvisioning.credentialID(routeID: "gateway", generation: 2)
            let identifiers = try await Self.strings("id", on: app, """
                SELECT id FROM integration_credential_versions WHERE credential_id = \(bind: next)
                """)
            #expect(identifiers.isEmpty)
            #expect(provider.writes.withLock { $0 } == 1)
        }
    }
}
