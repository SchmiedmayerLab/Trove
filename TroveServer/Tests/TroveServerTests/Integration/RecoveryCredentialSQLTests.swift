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


@Suite(.enabled(if: Environment.get("TROVE_TEST_POSTGRES_PORT") != nil, "Requires isolated PostgreSQL"))
struct RecoveryCredentialSQLTests {
    private typealias Verifier = RecoveryCredentialVerification

    enum ReferenceCase: CaseIterable { case google, aws, wrongAWSOwner }

    private static func inferenceReference(
        _ context: ManagedInferenceCredentialStore.Context, kind: ReferenceCase
    ) throws -> ManagedCredentialVault.Reference {
        if kind != .google {
            let name = try AWSTeamCredentialVault.secretName(
                namespace: "fixture-team", groupID: kind == .wrongAWSOwner ? UUID() : context.groupID, connectionID: context.connectionID
            )
            let secret = try ManagedCredentialVault.AWSSecret(region: "us-west-2", name: name, accountID: "111122223333")
            return .init(
                resource: secret.resource.name,
                version: context.credentialRevision.uuidString.lowercased(),
                secretARN: "arn:aws:secretsmanager:us-west-2:111122223333:secret:\(name)-ABC123"
            )
        }
        return .init(resource: try ManagedCredentialVault.Resource(projectNumber: 1, secretID: "fixture").name, version: "7")
    }

    private static func seedInference(
        _ context: ManagedInferenceCredentialStore.Context, reference: ManagedCredentialVault.Reference, sql: any SQLDatabase
    ) async throws {
        try await sql.raw("""
            INSERT INTO inference_connections (id, group_id, label, route_id)
            VALUES (\(bind: context.connectionID), \(bind: context.groupID), 'Fixture', 'fixture')
            """)
            .run()
        try await sql.raw("""
            INSERT INTO inference_credential_versions (id, connection_id, secret_resource, aws_secret_arn, state, created_at)
            VALUES (\(bind: context.credentialRevision), \(bind: context.connectionID), \(bind: reference.resource),
                \(bind: reference.secretARN), 'dispatching', CURRENT_TIMESTAMP)
            """)
            .run()
        let googleVersion = reference.secretARN == nil ? Int64(reference.version) : nil
        let awsVersion = reference.secretARN == nil ? nil : reference.version
        try await sql.raw("""
            UPDATE inference_credential_versions SET state = 'confirmed', secret_version = \(bind: googleVersion),
                aws_secret_version = \(bind: awsVersion) WHERE id = \(bind: context.credentialRevision)
            """)
            .run()
    }

    private static func expectActive(_ versionID: UUID, on database: any Database) async throws {
        let sql = try #require(database as? any SQLDatabase)
        let row = try #require(try await sql.raw("SELECT state FROM public.integration_credential_versions WHERE id = \(bind: versionID)").first())
        #expect(try row.decode(column: "state", as: String.self) == "active")
    }

    @Test(arguments: ReferenceCase.allCases)
    func inferenceProofReadsRecoveredNumericAndAWSVersions(kind: ReferenceCase) async throws {
        try await TestApp.withApp(token: .none) { app, _ in
            let sql = try #require(app.db as? any SQLDatabase)
            let group = try await GroupFixtures.createGroup(on: app.db).requireId()
            let connection = UUID(), version = UUID()
            let context = ManagedInferenceCredentialStore.Context(groupID: group, connectionID: connection, credentialRevision: version)
            let reference = try Self.inferenceReference(context, kind: kind)
            try await Self.seedInference(context, reference: reference, sql: sql)
            let encryption = try CredentialEncryption(currentKeyID: "fixture", keys: ["fixture": SymmetricKey(size: .bits256)])
            let envelope = try encryption.seal(Data("synthetic-fixture".utf8), authenticatedData: context.authenticatedData(keyID:))
            let protected = try Verifier.ProtectedVersion(reference: reference, envelope: JSONEncoder().encode(envelope))
            let verify: @Sendable () async throws -> Verifier.Evidence = {
                try await app.db.transaction { transaction in
                    try await RecoveryProofSnapshot.prepare(on: transaction)
                    return try await Verifier.verifyInferenceVersion(version, protected: protected, encryption: encryption, on: transaction)
                }
            }
            if kind == .wrongAWSOwner {
                await #expect(throws: Verifier.Failure.unavailable) { try await verify() }
            } else {
                #expect(try await verify().authenticatedVersions == 1)
            }
            await #expect(throws: Verifier.Failure.unavailable) {
                try await app.db.transaction { transaction in
                    try await RecoveryProofSnapshot.prepare(on: transaction)
                    return try await Verifier.verifyInferenceVersion(UUID(), protected: protected, encryption: encryption, on: transaction)
                }
            }
            let row = try #require(try await sql.raw("SELECT state FROM public.inference_credential_versions WHERE id = \(bind: version)").first())
            #expect(try row.decode(column: "state", as: String.self) == "confirmed")
        }
    }

    @Test(arguments: [true, false])
    func platformProofUsesRecoveredRotationReceiptAndNativeTarget(correctOwner: Bool) async throws {
        try await TestApp.withApp(token: .none) { app, _ in
            let route = InferenceConnectionService.ReviewedCredentialRoute(
                id: "fixture", generation: 1, evidenceSHA256: String(repeating: "a", count: 64)
            )
            let binding = try PlatformCredentialRotation.Binding(credentialID: UUID(), versionID: UUID(), target: route.target())
            let encryption = try CredentialEncryption(currentKeyID: "fixture", keys: ["fixture": SymmetricKey(size: .bits256)])
            let protected = try await Self.seedPlatform(binding, correctOwner: correctOwner, encryption: encryption, on: app.db)
            let verify: @Sendable () async throws -> Verifier.Evidence = {
                try await app.db.transaction { transaction in
                    try await RecoveryProofSnapshot.prepare(on: transaction)
                    return try await Verifier.verifyPlatformVersion(binding.versionID, protected: protected, encryption: encryption, on: transaction)
                }
            }
            if correctOwner {
                #expect(try await verify().authenticatedVersions == 1)
            } else {
                await #expect(throws: Verifier.Failure.unavailable) { try await verify() }
            }
            try await Self.expectActive(binding.versionID, on: app.db)
        }
    }
}


extension RecoveryCredentialSQLTests {
    private static func seedPlatform(
        _ binding: PlatformCredentialRotation.Binding, correctOwner: Bool, encryption: CredentialEncryption, on database: any Database
    ) async throws -> Verifier.ProtectedVersion {
        try await database.transaction {
            try await IntegrationCredentialRepository.createPlatformCredential(
                id: binding.credentialID,
                label: "Fixture",
                target: binding.target,
                on: $0,
                refreshAuthority: { IntegrationCredentialRepositoryTests.platformActor }
            )
        }
        let name = try InferenceServingConfiguration.AWSSecretTarget.platformSecretName(
            namespace: "fixture-platform", credentialID: correctOwner ? binding.credentialID : UUID()
        )
        let secret = try ManagedCredentialVault.AWSSecret(region: "us-west-2", name: name, accountID: "111122223333")
        let reference = ManagedCredentialVault.Reference(
            resource: secret.resource.name,
            version: binding.versionID.uuidString.lowercased(),
            secretARN: "arn:aws:secretsmanager:us-west-2:111122223333:secret:\(name)-ABC123"
        )
        let stored = Mutex<Data?>(nil)
        let vault = ManagedCredentialVault(resource: secret.resource, encryption: encryption) { bytes, _, _ in
            {
                stored.withLock { $0 = bytes }
                return .init(response: { reference }, cancel: {})
            }
        } prepareRead: { _ in throw Verifier.Failure.unavailable }
        let rotation = PlatformCredentialRotation(database: database, vault: vault, lockReviewedTarget: { _, _ in }) {
            IntegrationCredentialRepositoryTests.platformActor
        }
        _ = try await rotation.rotate(Data("synthetic-fixture".utf8), binding: binding, expectedVersionID: nil) { bytes in
            guard ManagedInferenceCredentialStore.isValidCredential(bytes) else { throw Verifier.Failure.unavailable }
        }
        return .init(reference: reference, envelope: try #require(stored.withLock { $0 }))
    }
}
