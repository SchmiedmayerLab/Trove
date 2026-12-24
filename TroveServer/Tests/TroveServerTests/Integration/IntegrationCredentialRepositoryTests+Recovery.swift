// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Crypto
import Fluent
import Foundation
import SQLKit
import Synchronization
import Testing
@testable import TroveServer
import Vapor


extension IntegrationCredentialRepositoryTests {
    private final class RecoveryAttempts: Sendable {
        let writes = Mutex<[String?]>([])
        let uncertainEnvelope = Mutex<Data?>(nil)
        let recoveryReads = Mutex<[ManagedCredentialVault.Reference]>([])
    }

    private static func fixtureARN(suffix: String) -> String {
        let region = "us-west-2"
        let account = "123456789012"
        return "arn:aws:secretsmanager:\(region):\(account):secret:fixture-\(suffix)"
    }

    private static func uncertainVault(
        resource: ManagedCredentialVault.Resource, attempts: RecoveryAttempts, readVersion: String? = "2", initialARN: String? = nil
    ) throws -> ManagedCredentialVault {
        let encryption = try CredentialEncryption(currentKeyID: "fixture", keys: ["fixture": SymmetricKey(size: .bits256)])
        return ManagedCredentialVault(resource: resource, encryption: encryption) { sealed, attemptID, ownedARN in
            {
                attempts.writes.withLock { $0.append(ownedARN) }
                if ownedARN == nil, let initialARN {
                    return .init(response: {
                        .init(resource: resource.name, version: attemptID.uuidString.lowercased(), secretARN: initialARN)
                    }, cancel: {})
                }
                attempts.uncertainEnvelope.withLock { $0 = sealed }
                return .init(response: { throw ManagedCredentialVault.Failure.unavailable }, cancel: {})
            }
        } prepareRead: { reference in
            attempts.recoveryReads.withLock { $0.append(reference) }
            return {
                guard readVersion == nil || reference.version == readVersion,
                      let sealed = attempts.uncertainEnvelope.withLock({ $0 }) else {
                    throw ManagedCredentialVault.Failure.unavailable
                }
                return .init(response: { sealed }, cancel: {})
            }
        }
    }

    private static func expectUncertain(_ versionID: UUID, on database: any Database) async throws {
        let sql = try #require(database as? any SQLDatabase)
        let row = try #require(try await sql.raw("""
            SELECT state, secret_version, secret_arn FROM integration_credential_versions WHERE id = \(bind: versionID)
            """)
            .first())
        #expect(try row.decode(column: "state", as: String.self) == "uncertain")
        #expect(try row.decode(column: "secret_version", as: String?.self) == nil)
        #expect(try row.decode(column: "secret_arn", as: String?.self) == nil)
    }

    @Test
    func lostRotationReceiptRecoversFromTheMatchingEnvelopeWithoutSendingAgain() async throws {
        try await TestApp.withApp { app, _ in
            let group = try await GroupFixtures.createGroup(on: app.db, name: "Lost receipt team").requireId()
            let fixture = Fixture()
            try await app.db.transaction { try await Self.seed(fixture, group: group, on: $0) }

            let attempts = RecoveryAttempts()
            let resource = try ManagedCredentialVault.Resource(projectNumber: 1, secretID: "fixture")
            let vault = try Self.uncertainVault(resource: resource, attempts: attempts)
            let rotation = PlatformCredentialRotation(
                database: app.db, vault: vault, lockReviewedTarget: { _, _ in }, prepareAuthority: { Self.platformActor }
            )
            let binding = PlatformCredentialRotation.Binding(credentialID: fixture.credential, versionID: UUID(), target: fixture.target)
            await #expect(throws: ManagedCredentialVault.Failure.writeUnconfirmed) {
                try await rotation.rotate(Data("synthetic-secret".utf8), binding: binding, expectedVersionID: fixture.version, validate: { _ in })
            }
            let unrelated = ManagedCredentialVault.Reference(resource: fixture.resource, version: "3")
            await #expect(throws: ManagedCredentialVault.Failure.unavailable) {
                try await rotation.recover(binding, reference: unrelated, expectedVersionID: fixture.version)
            }
            let reference = ManagedCredentialVault.Reference(resource: fixture.resource, version: "2")
            for _ in 0..<2 {
                let recovered = try await rotation.recover(binding, reference: reference, expectedVersionID: fixture.version)
                #expect(recovered == binding.versionID)
            }
            #expect(attempts.writes.withLock { $0 } == [nil])
        }
    }

    @Test
    func lostFirstAWSReceiptKeepsTheAttemptUncertainWithoutReadingTheCandidateARN() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = Fixture()
            try await app.db.transaction {
                try await IntegrationCredentialRepository.createPlatformCredential(
                    id: fixture.credential, label: "Fixture credential", target: fixture.target, on: $0, refreshAuthority: { Self.platformActor }
                )
            }
            let attempts = RecoveryAttempts()
            let secret = try ManagedCredentialVault.AWSSecret(region: "us-west-2", name: "fixture", accountID: "123456789012")
            let vault = try Self.uncertainVault(resource: secret.resource, attempts: attempts, readVersion: nil)
            let rotation = PlatformCredentialRotation(
                database: app.db, vault: vault, lockReviewedTarget: { _, _ in }, prepareAuthority: { Self.platformActor }
            )
            let binding = PlatformCredentialRotation.Binding(credentialID: fixture.credential, versionID: fixture.version, target: fixture.target)
            await #expect(throws: ManagedCredentialVault.Failure.writeUnconfirmed) {
                try await rotation.rotate(Data("synthetic-secret".utf8), binding: binding, expectedVersionID: nil, validate: { _ in })
            }

            let alternateARN = Self.fixtureARN(suffix: "Z9y8x7")
            try #require(secret.ownsARN(alternateARN))
            let candidate = ManagedCredentialVault.Reference(
                resource: secret.resource.name, version: binding.versionID.uuidString.lowercased(), secretARN: alternateARN
            )
            await #expect(throws: IntegrationCredentialRepository.Failure.unavailable) {
                try await rotation.recover(binding, reference: candidate, expectedVersionID: nil)
            }
            try await Self.expectUncertain(binding.versionID, on: app.db)
            #expect(attempts.recoveryReads.withLock { $0 }.isEmpty)
            #expect(attempts.writes.withLock { $0 } == [nil])
        }
    }

    @Test
    func lostAWSRotationReceiptRequiresTheStoredARNAndCanonicalAttemptVersion() async throws {
        let resource = try ManagedCredentialVault.Resource(awsRegion: "us-west-2", secretName: "fixture")
        let arn = Self.fixtureARN(suffix: "a1b2K3")
        let alternateARN = Self.fixtureARN(suffix: "Z9y8x7")
        let versionID = try #require(UUID(uuidString: "ae782f18-f1b3-4d3b-83a2-94f1dcfc2af9"))
        let canonicalVersion = versionID.uuidString.lowercased()
        let denied = [
            ManagedCredentialVault.Reference(resource: resource.name, version: "be782f18-f1b3-4d3b-83a2-94f1dcfc2af9", secretARN: arn),
            ManagedCredentialVault.Reference(resource: resource.name, version: versionID.uuidString, secretARN: arn),
            ManagedCredentialVault.Reference(resource: resource.name, version: canonicalVersion),
            ManagedCredentialVault.Reference(resource: resource.name, version: canonicalVersion, secretARN: alternateARN)
        ]
        let correct = ManagedCredentialVault.Reference(resource: resource.name, version: canonicalVersion, secretARN: arn)

        try await TestApp.withApp { app, _ in
            let fixture = Fixture()
            try await app.db.transaction {
                try await IntegrationCredentialRepository.createPlatformCredential(
                    id: fixture.credential, label: "Fixture credential", target: fixture.target, on: $0, refreshAuthority: { Self.platformActor }
                )
            }
            let attempts = RecoveryAttempts()
            let vault = try Self.uncertainVault(resource: resource, attempts: attempts, readVersion: nil, initialARN: arn)
            let rotation = PlatformCredentialRotation(
                database: app.db, vault: vault, lockReviewedTarget: { _, _ in }, prepareAuthority: { Self.platformActor }
            )
            let initial = PlatformCredentialRotation.Binding(credentialID: fixture.credential, versionID: fixture.version, target: fixture.target)
            let registered = try await rotation.rotate(Data("synthetic-initial".utf8), binding: initial, expectedVersionID: nil, validate: { _ in })
            #expect(registered == fixture.version)

            let binding = PlatformCredentialRotation.Binding(credentialID: fixture.credential, versionID: versionID, target: fixture.target)
            await #expect(throws: ManagedCredentialVault.Failure.writeUnconfirmed) {
                try await rotation.rotate(Data("synthetic-secret".utf8), binding: binding, expectedVersionID: fixture.version, validate: { _ in })
            }

            for reference in denied {
                await #expect(throws: IntegrationCredentialRepository.Failure.unavailable) {
                    try await rotation.recover(binding, reference: reference, expectedVersionID: fixture.version)
                }
            }
            try await Self.expectUncertain(versionID, on: app.db)
            #expect(attempts.recoveryReads.withLock { $0 }.isEmpty)

            for _ in 0..<2 {
                #expect(try await rotation.recover(binding, reference: correct, expectedVersionID: fixture.version) == versionID)
            }
            #expect(attempts.recoveryReads.withLock { $0 } == [correct])
            #expect(attempts.writes.withLock { $0 } == [nil, arn])
        }
    }
}
