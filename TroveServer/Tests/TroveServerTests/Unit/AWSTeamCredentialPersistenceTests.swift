// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Crypto
import Fluent
import FluentSQLiteDriver
import Foundation
import SQLKit
import Synchronization
import Testing
@testable import TroveServer
import Vapor


struct AWSTeamCredentialPersistenceTests {
    private typealias Context = ManagedInferenceCredentialStore.Context

    private static let route = "fixture-team"
    private static let credential = Data("fixture-team-credential".utf8)
    private static let actor = AuditEvent.Context(actor: .init(issuer: "https://fixture.invalid", subject: "fixture-admin"))

    private static func withDatabase(
        context: Context,
        perform: (any Database, any SQLDatabase) async throws -> Void
    ) async throws {
        let app = try await TestApp.makeApplication()
        do {
            app.databases.use(.sqlite(.memory), as: .sqlite, isDefault: true)
            let database = app.db
            let sql = try #require(database as? any SQLDatabase)
            try await sql.raw("CREATE TABLE groups (id UUID PRIMARY KEY NOT NULL)").run()
            // Audit events reference account attribute receipts.
            try await sql.raw("CREATE TABLE account_attribute_disclosures (receipt_id UUID PRIMARY KEY NOT NULL)").run()
            try await CreateAuditEvents().prepare(on: database)
            try await CreateIntegrationCredentials().prepare(on: database)
            try await CreateInferenceConnections().prepare(on: database)
            try await sql.raw("INSERT INTO groups (id) VALUES (\(bind: context.groupID))").run()
            try await sql.raw("""
                INSERT INTO inference_connections (id, group_id, route_id, label)
                VALUES (\(bind: context.connectionID), \(bind: context.groupID), \(bind: route), 'Fixture')
                """)
                    .run()
            try await perform(database, sql)
        } catch {
            try? await app.asyncShutdown()
            throw error
        }
        try await app.asyncShutdown()
    }

    private static func secondRevision(_ context: Context) -> Context {
        .init(groupID: context.groupID, connectionID: context.connectionID, credentialRevision: UUID())
    }

    private static func write(
        store: ManagedInferenceCredentialStore,
        context: Context,
        writes: InferenceCredentialWrites,
        reservedARN: String? = nil
    ) async throws -> ManagedInferenceCredentialStore.ConfirmedWrite {
        try await store.reserveAndAdd(credential, context: context, registeredRouteID: route, writes: writes) {
            { transaction, group in
                #expect(group == context.groupID && transaction.inTransaction)
                let sql = try #require(transaction as? any SQLDatabase)
                let row = try await sql.raw("""
                    SELECT aws_secret_arn, aws_secret_version, state FROM inference_credential_versions
                    WHERE id = \(bind: context.credentialRevision) AND state = 'dispatching'
                    """)
                        .first()
                if let row {
                    #expect(try row.decode(column: "aws_secret_arn", as: String?.self) == reservedARN)
                    #expect(try row.decode(column: "aws_secret_version", as: String?.self) == nil)
                    #expect(try row.decode(column: "state", as: String.self) == "dispatching")
                }
                return actor
            }
        }
    }

    @Test
    func exactAWSReceiptSurvivesReservationRotationAndRead() async throws {
        try await AWSCredentialVaultTests.withTeamVault { team, first, transport in
            try await Self.withDatabase(context: first) { database, sql in
                let store = ManagedInferenceCredentialStore(aws: team)
                let writes = InferenceCredentialWrites(database: database)
                let confirmed = try await Self.write(store: store, context: first, writes: writes)
                try await writes.activate(confirmed, registeredRouteID: Self.route) { _, _ in Self.actor }
                let next = Self.secondRevision(first)
                let replacement = try await Self.write(store: store, context: next, writes: writes, reservedARN: transport.arn)
                try await writes.activate(replacement, registeredRouteID: Self.route) { _, _ in Self.actor }
                let persisted = try #require(await sql.raw("""
                    SELECT secret_resource, CAST(secret_version AS BIGINT) AS secret_version, aws_secret_arn, aws_secret_version
                    FROM inference_credential_versions WHERE state = 'active'
                    """)
                        .first(decoding: ManagedInferenceCredentialStore.Reference.self))
                #expect(persisted == replacement.reference)
                #expect(persisted.awsReceipt == .init(arn: transport.arn, version: next.credentialRevision.uuidString.lowercased()))
                #expect(try await store.access(persisted, context: next) { submit in try await submit() } == Self.credential)
                await #expect(throws: InferenceCredentialWrites.Failure.unavailable) {
                    try await Self.write(store: store, context: next, writes: writes)
                }
                await #expect(throws: (any Error).self) {
                    try await sql.raw("""
                        UPDATE inference_credential_versions SET aws_secret_version = \(bind: UUID().uuidString.lowercased())
                        WHERE id = \(bind: next.credentialRevision)
                        """)
                            .run()
                }
                #expect(transport.state.withLock { $0.operations } == [
                    "secretsmanager.CreateSecret", "secretsmanager.PutSecretValue", "secretsmanager.GetSecretValue"
                ])
            }
        }
    }

    @Test
    func unknownARNFencesBothRetryAndAnotherWrite() async throws {
        try await AWSCredentialVaultTests.withTeamVault(reply: .wrongAccount) { team, first, transport in
            try await Self.withDatabase(context: first) { database, sql in
                let store = ManagedInferenceCredentialStore(aws: team)
                let writes = InferenceCredentialWrites(database: database)
                await #expect(throws: ManagedInferenceCredentialStore.Failure.writeUnconfirmed) {
                    try await Self.write(store: store, context: first, writes: writes)
                }
                let row = try #require(await sql.raw("""
                    SELECT aws_secret_arn, aws_secret_version, state FROM inference_credential_versions
                    WHERE id = \(bind: first.credentialRevision)
                    """)
                        .first())
                #expect(try row.decode(column: "aws_secret_arn", as: String?.self) == nil)
                #expect(try row.decode(column: "aws_secret_version", as: String?.self) == nil)
                #expect(try row.decode(column: "state", as: String.self) == "uncertain")
                for attempt in [first, Self.secondRevision(first)] {
                    await #expect(throws: InferenceCredentialWrites.Failure.unavailable) {
                        try await Self.write(store: store, context: attempt, writes: writes)
                    }
                }
                #expect(transport.state.withLock { $0.prepared } == ["secretsmanager.CreateSecret"])
                #expect(transport.state.withLock { $0.operations } == ["secretsmanager.CreateSecret"])
            }
        }
    }
}


extension AWSTeamCredentialPersistenceTests {
    @Test
    func anUnconfirmedRotationKeepsTheOwnedARNAndPriorActiveVersion() async throws {
        try await AWSCredentialVaultTests.withTeamVault(reply: .wrongVersion) { team, first, transport in
            try await Self.withDatabase(context: first) { database, sql in
                let store = ManagedInferenceCredentialStore(aws: team)
                let writes = InferenceCredentialWrites(database: database)
                let initial = try await Self.write(store: store, context: first, writes: writes)
                try await writes.activate(initial, registeredRouteID: Self.route) { _, _ in Self.actor }
                let rotation = Self.secondRevision(first)
                await #expect(throws: ManagedInferenceCredentialStore.Failure.writeUnconfirmed) {
                    try await Self.write(store: store, context: rotation, writes: writes, reservedARN: transport.arn)
                }
                let row = try #require(await sql.raw("""
                    SELECT aws_secret_arn, aws_secret_version, state FROM inference_credential_versions
                    WHERE id = \(bind: rotation.credentialRevision)
                    """)
                    .first())
                #expect(try row.decode(column: "aws_secret_arn", as: String?.self) == transport.arn)
                #expect(try row.decode(column: "aws_secret_version", as: String?.self) == nil)
                #expect(try row.decode(column: "state", as: String.self) == "uncertain")
                let active = try #require(await sql.raw("""
                    SELECT secret_resource, CAST(secret_version AS BIGINT) AS secret_version, aws_secret_arn, aws_secret_version
                    FROM inference_credential_versions WHERE state = 'active'
                    """)
                    .first(decoding: ManagedInferenceCredentialStore.Reference.self))
                #expect(active == initial.reference)
                await #expect(throws: InferenceCredentialWrites.Failure.unavailable) {
                    try await Self.write(store: store, context: Self.secondRevision(first), writes: writes)
                }
                #expect(transport.state.withLock { $0.operations } == ["secretsmanager.CreateSecret", "secretsmanager.PutSecretValue"])
            }
        }
    }

    @Test
    func googleTeamCredentialKeepsItsNumericVersionAndEncryptionEnvelope() async throws {
        let groupID = UUID()
        let context = Context(groupID: groupID, connectionID: UUID(), credentialRevision: UUID())
        let encryption = try CredentialEncryption(currentKeyID: "fixture", keys: ["fixture": SymmetricKey(size: .bits256)])
        let resource = try ManagedInferenceCredentialStore.Resource(projectNumber: 1, secretID: "fixture-\(groupID.uuidString.lowercased())")
        let wire = "https://secretmanager.googleapis.com/v1/\(resource.name)"
        let storedBody = Mutex<Data?>(nil)
        let store = ManagedInferenceCredentialStore(resource: resource, encryption: encryption) { method, destination, body in
            if method == .post {
                #expect(destination.absoluteString == wire + ":addVersion")
                return .write {
                    storedBody.withLock { $0 = body }
                    let reply = #"{"name":"\#(resource.name)/versions/7","state":"ENABLED"}"#
                    return .init(response: { Data(reply.utf8) }, cancel: {})
                }
            }
            #expect(destination.absoluteString == wire + "/versions/7:access")
            return .read {
                .init(response: {
                    let request = try #require(storedBody.withLock { $0 })
                    let payload = try #require(JSONSerialization.jsonObject(with: request) as? [String: Any])
                    var response = payload
                    response["name"] = resource.name + "/versions/7"
                    return try JSONSerialization.data(withJSONObject: response)
                }, cancel: {})
            }
        }
        try await Self.withDatabase(context: context) { database, sql in
            let writes = InferenceCredentialWrites(database: database)
            let confirmed = try await Self.write(store: store, context: context, writes: writes)
            try await writes.activate(confirmed, registeredRouteID: Self.route) { _, _ in Self.actor }
            let row = try #require(await sql.raw("""
                SELECT secret_resource, CAST(secret_version AS BIGINT) AS secret_version, aws_secret_arn, aws_secret_version
                FROM inference_credential_versions WHERE state = 'active'
                """)
                .first(decoding: ManagedInferenceCredentialStore.Reference.self))
            #expect(row.version == 7 && row.awsReceipt == nil)
            #expect(try await store.access(row, context: context) { submit in try await submit() } == Self.credential)
        }
    }
}


extension AWSTeamCredentialPersistenceTests {
    @Test
    func wrongGroupAndDisabledConnectionCannotReserveOrPrepare() async throws {
        try await AWSCredentialVaultTests.withTeamVault { team, context, transport in
            try await Self.withDatabase(context: context) { database, sql in
                let store = ManagedInferenceCredentialStore(aws: team)
                let writes = InferenceCredentialWrites(database: database)
                let foreign = Context(groupID: UUID(), connectionID: context.connectionID, credentialRevision: UUID())
                await #expect(throws: InferenceCredentialWrites.Failure.unavailable) {
                    try await Self.write(store: store, context: foreign, writes: writes)
                }
                try await sql.raw("""
                    UPDATE inference_connections SET disabled_at = CURRENT_TIMESTAMP WHERE id = \(bind: context.connectionID)
                    """)
                    .run()
                await #expect(throws: InferenceCredentialWrites.Failure.unavailable) {
                    try await Self.write(store: store, context: context, writes: writes)
                }
                let row = try await sql.raw("SELECT id FROM inference_credential_versions LIMIT 1").first()
                #expect(row == nil)
                #expect(transport.state.withLock { $0.prepared.isEmpty && $0.operations.isEmpty })
            }
        }
    }
}


extension AWSTeamCredentialPersistenceTests {
    @Test
    func signerFailureLeavesRevisionAvailableToRetry() async throws {
        let attempts = Mutex(0)
        try await AWSCredentialVaultTests.withTeamVault(beforeSigning: {
            let attempt = attempts.withLock {
                $0 += 1
                return $0
            }
            if attempt == 1 { throw ManagedCredentialVault.Failure.unavailable }
        }) { team, context, transport in
            try await Self.withDatabase(context: context) { database, sql in
                let store = ManagedInferenceCredentialStore(aws: team)
                let writes = InferenceCredentialWrites(database: database)
                await #expect(throws: ManagedCredentialVault.Failure.unavailable) {
                    try await Self.write(store: store, context: context, writes: writes)
                }
                let row = try await sql.raw("SELECT id FROM inference_credential_versions").first()
                #expect(row == nil)
                #expect(transport.state.withLock { $0.prepared.isEmpty && $0.operations.isEmpty })
                let result = try await Self.write(store: store, context: context, writes: writes)
                #expect(result.reference.awsReceipt?.version == context.credentialRevision.uuidString.lowercased())
                #expect(transport.state.withLock { $0.operations } == ["secretsmanager.CreateSecret"])
            }
        }
    }

    @Test
    func lostRotationRecoversOnlyTheBoundVersion() async throws {
        try await AWSCredentialVaultTests.withTeamVault(reply: .lostPut) { team, first, transport in
            try await Self.withDatabase(context: first) { database, _ in
                let store = ManagedInferenceCredentialStore(aws: team)
                let writes = InferenceCredentialWrites(database: database)
                let original = try await Self.write(store: store, context: first, writes: writes)
                try await writes.activate(original, registeredRouteID: Self.route) { _, _ in Self.actor }
                let rotation = Self.secondRevision(first)
                let version = rotation.credentialRevision.uuidString.lowercased()
                let replacement = Data("synthetic-replacement".utf8)
                @Sendable
                func rotate() async throws -> ManagedInferenceCredentialStore.ConfirmedWrite {
                    try await store.reserveAndAdd(replacement, context: rotation, registeredRouteID: Self.route, writes: writes) {
                        { _, _ in Self.actor }
                    }
                }
                await #expect(throws: ManagedInferenceCredentialStore.Failure.writeUnconfirmed) { try await rotate() }
                #expect(try await store.access(original.reference, context: first) { submit in try await submit() } == Self.credential)
                let payload = try #require(transport.state.withLock { $0.payloads[version] })
                transport.state.withLock { $0.payloads[version] = $0.payloads[first.credentialRevision.uuidString.lowercased()] }
                await #expect(throws: ManagedCredentialVault.Failure.unavailable) { try await rotate() }
                transport.state.withLock { $0.payloads[version] = payload }
                let confirmed = try await rotate()
                #expect(confirmed.reference.awsReceipt == .init(arn: transport.arn, version: version))
                try await writes.activate(confirmed, registeredRouteID: Self.route) { _, _ in Self.actor }
                #expect(try await store.access(confirmed.reference, context: rotation) { submit in try await submit() } == replacement)
                #expect(transport.state.withLock { $0.operations } == [
                    "secretsmanager.CreateSecret", "secretsmanager.PutSecretValue", "secretsmanager.GetSecretValue",
                    "secretsmanager.GetSecretValue", "secretsmanager.GetSecretValue", "secretsmanager.GetSecretValue"
                ])
            }
        }
    }
}


extension AWSTeamCredentialPersistenceTests {
    static func verifyAWSVersionConstraint(connection: UUID, on sql: any SQLDatabase) async throws {
        let revision = try #require(UUID(uuidString: "ABCDEF01-2345-4678-9ABC-DEF012345678"))
        let canonical = revision.uuidString.lowercased()
        try await sql.raw("""
            INSERT INTO inference_credential_versions (id, connection_id, secret_resource, state, created_at)
            VALUES (\(bind: revision), \(bind: connection), 'aws-secrets-manager/us-west-2/fixture-team', 'dispatching', CURRENT_TIMESTAMP)
            """)
            .run()
        func confirm(_ version: String) async throws {
            try await sql.raw("""
                UPDATE inference_credential_versions
                SET state = 'confirmed', aws_secret_arn = 'arn:aws:secretsmanager:us-west-2:123456789012:secret:fixture-team-a1b2c3',
                    aws_secret_version = \(bind: version)
                WHERE id = \(bind: revision)
                """)
                .run()
        }
        for invalid in [canonical.uppercased(), UUID().uuidString.lowercased(), canonical + "0"] {
            await #expect(throws: (any Error).self) { try await confirm(invalid) }
        }
        try await confirm(canonical)
    }

    @Test
    func sqliteConfirmationRequiresCanonicalRowUUID() async throws {
        let context = Context(groupID: UUID(), connectionID: UUID(), credentialRevision: UUID())
        try await Self.withDatabase(context: context) { _, sql in
            try await Self.verifyAWSVersionConstraint(connection: context.connectionID, on: sql)
        }
    }
}


extension AWSTeamCredentialPersistenceTests {
    @Test
    func custodyEstablishedDuringSigningInvalidatesPreparedCreate() async throws {
        try await AWSCredentialVaultTests.withTeamVault { team, context, transport in
            try await Self.withDatabase(context: context) { database, sql in
                let store = ManagedInferenceCredentialStore(aws: team)
                let writes = InferenceCredentialWrites(database: database)
                await #expect(throws: InferenceCredentialWrites.Failure.unavailable) {
                    try await store.reserveAndAdd(Self.credential, context: context, registeredRouteID: Self.route, writes: writes) {
                        if transport.state.withLock({ $0.prepared.count == 1 }) {
                            let other = try await Self.write(store: store, context: Self.secondRevision(context), writes: writes)
                            try await writes.activate(other, registeredRouteID: Self.route) { _, _ in Self.actor }
                        }
                        return { _, _ in Self.actor }
                    }
                }
                let stale = try await sql.raw("SELECT id FROM inference_credential_versions WHERE id = \(bind: context.credentialRevision)").first()
                #expect(stale == nil)
                #expect(transport.state.withLock { $0.operations } == ["secretsmanager.CreateSecret"])
            }
        }
    }

    @Test(arguments: [2, 3])
    func recoveryRequiresCurrentAuthorityAtReadAndConfirmation(refusal: Int) async throws {
        try await AWSCredentialVaultTests.withTeamVault(reply: .lostPut) { team, first, transport in
            try await Self.withDatabase(context: first) { database, sql in
                let store = ManagedInferenceCredentialStore(aws: team)
                let writes = InferenceCredentialWrites(database: database)
                let active = try await Self.write(store: store, context: first, writes: writes)
                try await writes.activate(active, registeredRouteID: Self.route) { _, _ in Self.actor }
                let rotation = Self.secondRevision(first)
                await #expect(throws: ManagedInferenceCredentialStore.Failure.writeUnconfirmed) {
                    try await Self.write(store: store, context: rotation, writes: writes, reservedARN: transport.arn)
                }
                let checks = Mutex(0)
                await #expect(throws: ManagedCredentialVault.Failure.unavailable) {
                    try await store.reserveAndAdd(Self.credential, context: rotation, registeredRouteID: Self.route, writes: writes) {
                        { _, _ in
                            let count = checks.withLock {
                                $0 += 1
                                return $0
                            }
                            guard count != refusal else { throw ManagedCredentialVault.Failure.unavailable }
                            return Self.actor
                        }
                    }
                }
                #expect(checks.withLock { $0 } == refusal)
                let row = try #require(await sql.raw("""
                    SELECT state FROM inference_credential_versions WHERE id = \(bind: rotation.credentialRevision)
                    """)
                    .first())
                #expect(try row.decode(column: "state", as: String.self) == "uncertain")
                let reads = refusal == 2 ? [] : ["secretsmanager.GetSecretValue"]
                #expect(transport.state.withLock { $0.operations } == ["secretsmanager.CreateSecret", "secretsmanager.PutSecretValue"] + reads)
            }
        }
    }
}
