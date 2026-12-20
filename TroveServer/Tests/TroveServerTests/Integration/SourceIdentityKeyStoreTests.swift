//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Crypto
import Fluent
import Foundation
import GroveFHIRContract
import SQLKit
import Testing
@testable import TroveServer
import Vapor


struct SourceIdentityKeyStoreTests {
    private enum Rollback: Error { case requested }

    @Test
    func repeatedRecoveryAndConcurrentEncryptionRotationRetainOneIdentity() async throws {
        try await Self.withSource { app, binding in
            let originalEncryption = SymmetricKey(size: .bits256)
            let nextEncryption = SymmetricKey(size: .bits256)
            let original = SourceIdentityKeyStore(keyring: try .init(currentKeyID: "first", keys: ["first": originalEncryption]))
            let created = try await app.db.transaction { try await original.provision(context: Self.context(binding), on: $0) }
            let rotated = SourceIdentityKeyStore(keyring: try .init(
                currentKeyID: "next", keys: ["first": originalEncryption, "next": nextEncryption]
            ))
            try await withThrowingTaskGroup(of: Void.self) { tasks in
                for _ in 0..<2 {
                    tasks.addTask {
                        let recovered = try await Self.recover(rotated, binding: binding, on: app.db)
                        #expect(recovered.key == created.key)
                        #expect(recovered.context.keyID == created.context.keyID)
                        #expect(recovered.context.repository == created.context.repository)
                    }
                }
                try await tasks.waitForAll()
            }
            let restarted = SourceIdentityKeyStore(keyring: try .init(currentKeyID: "next", keys: ["next": nextEncryption]))
            #expect(try await Self.recover(restarted, binding: binding, on: app.db).key == created.key)
            try await Self.expectCounts(keys: 1, envelopes: 2, on: app.db)
            await #expect(throws: SourceIdentityKeyring.Failure.recoveryUnavailable) {
                try await Self.recover(original, binding: binding, on: app.db)
            }
        }
    }

    @Test
    func recoveryNeverCreatesMissingKeysAndRejectsForeignOrRevokedSources() async throws {
        try await Self.withSource { app, binding in
            let store = try Self.store()
            await #expect(throws: SourceIdentityKeyring.Failure.recoveryUnavailable) {
                try await Self.recover(store, binding: binding, on: app.db)
            }
            try await Self.expectCounts(keys: 0, envelopes: 0, on: app.db)
            _ = try await app.db.transaction { try await store.provision(context: Self.context(binding), on: $0) }
            await #expect(throws: SourceIdentityKeyring.Failure.recoveryUnavailable) {
                try await app.db.transaction { try await store.recover(sourceID: binding.id, participantID: UUID(), on: $0) }
            }
            let sql = try #require(app.db as? any SQLDatabase)
            try await sql.raw("UPDATE source_bindings SET revoked_at = \(bind: Date().addingTimeInterval(1)) WHERE id = \(bind: binding.id)").run()
            await #expect(throws: SourceIdentityKeyring.Failure.recoveryUnavailable) {
                try await Self.recover(store, binding: binding, on: app.db)
            }
            try await Self.expectCounts(keys: 1, envelopes: 1, on: app.db)
        }
    }

    @Test(.enabled(if: Environment.get("TROVE_TEST_POSTGRES_PORT") != nil, "Requires isolated PostgreSQL"))
    func closedRecoveryAuthenticatesEveryHistoricalEnvelopeWithoutRotatingOrRevivingSource() async throws {
        try await Self.withSource { app, binding in
            let first = SymmetricKey(size: .bits256)
            let second = SymmetricKey(size: .bits256)
            let third = SymmetricKey(size: .bits256)
            let initialRing = try SourceIdentityKeyring(currentKeyID: "first", keys: ["first": first])
            let initial = SourceIdentityKeyStore(keyring: initialRing)
            _ = try await app.db.transaction { try await initial.provision(context: Self.context(binding), on: $0) }
            let secondRing = try SourceIdentityKeyring(currentKeyID: "second", keys: ["first": first, "second": second])
            let thirdRing = try SourceIdentityKeyring(currentKeyID: "third", keys: ["second": second, "third": third])
            _ = try await Self.recover(.init(keyring: secondRing), binding: binding, on: app.db)
            _ = try await Self.recover(.init(keyring: thirdRing), binding: binding, on: app.db)
            let sql = try #require(app.db as? any SQLDatabase)
            try await sql.raw("UPDATE source_bindings SET revoked_at = CURRENT_TIMESTAMP WHERE id = \(bind: binding.id)").run()
            let before = try await Self.envelopeSnapshot(sql)
            let rings = ["first": initialRing, "second": secondRing, "third": thirdRing]
            let proof = try await Self.verifyRecovery(rings, on: app.db, limits: .init(sources: 1, envelopes: 3))
            #expect(proof == .init(sources: 1, envelopes: 3, encryptionKeys: 3))
            await #expect(throws: SourceIdentityKeyring.Failure.recoveryUnavailable) {
                try await Self.verifyRecovery(rings, on: app.db, limits: .init(sources: 1, envelopes: 2))
            }
            await #expect(throws: SourceIdentityKeyring.Failure.recoveryUnavailable) {
                try await Self.verifyRecovery(["second": secondRing, "third": thirdRing], on: app.db)
            }
            let unchanged = before == (try await Self.envelopeSnapshot(sql))
            #expect(unchanged)
            let source = try #require(try await sql.raw("SELECT * FROM source_bindings WHERE id = \(bind: binding.id)").first())
            #expect(try SourceBinding(row: source).revokedAt != nil)
            try await Self.expectCounts(keys: 1, envelopes: 3, on: app.db)
        }
    }

    @Test(.enabled(if: Environment.get("TROVE_TEST_POSTGRES_PORT") != nil, "Requires isolated PostgreSQL"),
          arguments: ["ciphertext", "owner", "digest", "sequence"])
    func closedRecoveryRejectsDamagedHistoricalEvidenceEvenWithValidLatestEnvelope(damage: String) async throws {
        try await Self.withSource { app, binding in
            let first = try SourceIdentityKeyring(currentKeyID: "first", keys: ["first": SymmetricKey(size: .bits256)])
            let second = try SourceIdentityKeyring(currentKeyID: "second", keys: ["second": SymmetricKey(size: .bits256)])
            let third = try SourceIdentityKeyring(currentKeyID: "third", keys: ["third": SymmetricKey(size: .bits256)])
            let context = try Self.context(binding)
            let created = try await app.db.transaction { try await SourceIdentityKeyStore(keyring: first).provision(context: context, on: $0) }
            let changed = try SourceIdentityKeyContext(
                owner: (UUID(), context.sourceID),
                keyID: context.keyID,
                epoch: context.epoch,
                identifierRoot: context.identifierRoot,
                repository: context.repository
            )
            let historical = try second.seal(
                damage == "digest" ? SymmetricKey(size: .bits256) : created.key,
                context: damage == "owner" ? changed : context
            )
            var ciphertext = historical.sealedKey
            if damage == "ciphertext" { ciphertext[12] ^= 1 }
            let latest = try third.seal(created.key, context: context)
            let damagedEnvelope = SourceIdentityKeyring.Envelope(version: 1, encryptionKeyID: "second", sealedKey: ciphertext)
            let sql = try #require(app.db as? any SQLDatabase)
            let secondSequence: Int64 = damage == "sequence" ? 3 : 2
            for (envelope, sequence) in [(damagedEnvelope, secondSequence), (latest, secondSequence + 1)] {
                try await sql.raw("""
                    INSERT INTO source_identity_key_envelopes (source_id, encryption_key_id, version, sealed_key, sequence, created_at)
                    VALUES (\(bind: binding.id), \(bind: envelope.encryptionKeyID), 1, \(bind: envelope.sealedKey), \(bind: sequence), CURRENT_TIMESTAMP)
                    """)
                    .run()
            }
            let before = try await Self.envelopeSnapshot(sql)
            await #expect(throws: SourceIdentityKeyring.Failure.recoveryUnavailable) {
                try await Self.verifyRecovery(["first": first, "second": second, "third": third], on: app.db)
            }
            let unchanged = before == (try await Self.envelopeSnapshot(sql))
            #expect(unchanged)
        }
    }

    @Test(.enabled(if: Environment.get("TROVE_TEST_POSTGRES_PORT") != nil, "Requires isolated PostgreSQL"))
    func closedRecoveryRejectsMissingIdentityRatherThanProvisioningIt() async throws {
        try await Self.withSource { app, _ in
            await #expect(throws: SourceIdentityKeyring.Failure.recoveryUnavailable) {
                try await Self.verifyRecovery([:], on: app.db)
            }
            try await Self.expectCounts(keys: 0, envelopes: 0, on: app.db)
        }
    }

    @Test
    func failedTransactionRetainsNeitherNewIdentityNorRotatedEnvelope() async throws {
        try await Self.withSource { app, binding in
            let encryption = SymmetricKey(size: .bits256)
            let store = SourceIdentityKeyStore(keyring: try .init(currentKeyID: "first", keys: ["first": encryption]))
            await #expect(throws: Rollback.requested) {
                try await app.db.transaction { transaction in
                    _ = try await store.provision(context: Self.context(binding), on: transaction)
                    throw Rollback.requested
                }
            }
            try await Self.expectCounts(keys: 0, envelopes: 0, on: app.db)
            let created = try await app.db.transaction { try await store.provision(context: Self.context(binding), on: $0) }
            let rotating = SourceIdentityKeyStore(keyring: try .init(
                currentKeyID: "next", keys: ["first": encryption, "next": SymmetricKey(size: .bits256)]
            ))
            await #expect(throws: Rollback.requested) {
                try await app.db.transaction { transaction in
                    _ = try await rotating.recover(sourceID: binding.id, participantID: binding.participantID, on: transaction)
                    throw Rollback.requested
                }
            }
            try await Self.expectCounts(keys: 1, envelopes: 1, on: app.db)
            #expect(try await Self.recover(store, binding: binding, on: app.db).key == created.key)
        }
    }

    @Test
    func duplicateProvisioningAndMissingTransactionCannotReplaceAnIdentity() async throws {
        try await Self.withSource { app, binding in
            let store = try Self.store()
            let context = try Self.context(binding)
            await #expect(throws: AuditError.transactionRequired) { try await store.provision(context: context, on: app.db) }
            await #expect(throws: AuditError.transactionRequired) {
                try await store.recover(sourceID: binding.id, participantID: binding.participantID, on: app.db)
            }
            let created = try await app.db.transaction { try await store.provision(context: context, on: $0) }
            await #expect(throws: (any Error).self) {
                try await app.db.transaction { try await store.provision(context: context, on: $0) }
            }
            #expect(try await Self.recover(store, binding: binding, on: app.db).key == created.key)
            try await Self.expectCounts(keys: 1, envelopes: 1, on: app.db)
            await #expect(throws: CreateSourceIdentityKeys.RollbackError.retainedIdentity) {
                try await CreateSourceIdentityKeys().revert(on: app.db)
            }
        }
    }

    @Test
    func correctlyEncryptedReplacementKeyFailsTheImmutableIdentityCommitment() async throws {
        try await Self.withSource { app, binding in
            let encryption = SymmetricKey(size: .bits256)
            let original = SourceIdentityKeyStore(keyring: try .init(currentKeyID: "first", keys: ["first": encryption]))
            let context = try Self.context(binding)
            _ = try await app.db.transaction { try await original.provision(context: context, on: $0) }
            let other = try SourceIdentityKeyring(currentKeyID: "other", keys: ["other": encryption])
            let wrong = try other.seal(SymmetricKey(size: .bits256), context: context)
            let sql = try #require(app.db as? any SQLDatabase)
            try await sql.raw("""
                INSERT INTO source_identity_key_envelopes (source_id, encryption_key_id, version, sealed_key, sequence, created_at)
                VALUES (\(bind: binding.id), 'other', 1, \(bind: wrong.sealedKey), 2, CURRENT_TIMESTAMP)
                """)
                .run()
            await #expect(throws: SourceIdentityKeyring.Failure.recoveryUnavailable) {
                try await Self.recover(SourceIdentityKeyStore(keyring: other), binding: binding, on: app.db)
            }
            try await Self.expectCounts(keys: 1, envelopes: 2, on: app.db)
        }
    }

    @Test(arguments: ["source_identity_keys", "source_identity_key_envelopes"])
    func persistedIdentityAndEncryptionHistoryAreAppendOnly(table: String) async throws {
        try await Self.withSource { app, binding in
            let store = try Self.store()
            let created = try await app.db.transaction { try await store.provision(context: Self.context(binding), on: $0) }
            let sql = try #require(app.db as? any SQLDatabase)
            for statement in ["UPDATE \(table) SET source_id = source_id", "DELETE FROM \(table)"] {
                await #expect {
                    try await sql.raw(SQLQueryString(statement)).run()
                } throws: { ($0 as? any DatabaseError)?.isConstraintFailure == true }
            }
            if sql.dialect.name == "postgresql" {
                await #expect {
                    try await sql.raw("TRUNCATE \(ident: table) CASCADE").run()
                } throws: { ($0 as? any DatabaseError)?.isConstraintFailure == true }
            }
            #expect(try await Self.recover(store, binding: binding, on: app.db).key == created.key)
        }
    }
}


extension SourceIdentityKeyStoreTests {
    private static func store() throws -> SourceIdentityKeyStore {
        SourceIdentityKeyStore(keyring: try .init(currentKeyID: "current", keys: ["current": SymmetricKey(size: .bits256)]))
    }

    private static func context(_ binding: SourceBinding) throws -> SourceIdentityKeyContext {
        try .init(
            owner: (binding.participantID, binding.id),
            keyID: binding.keyID,
            epoch: KeyEpoch(1),
            identifierRoot: binding.identifierRoot,
            repository: BusinessIdentifier(system: IdentifierSystem(binding.identifierRoot + "/repository"), value: "healthkit")
        )
    }

    private static func recover(
        _ store: SourceIdentityKeyStore, binding: SourceBinding, on database: any Database
    ) async throws -> SourceIdentityKeyStore.Recovered {
        try await database.transaction { try await store.recover(sourceID: binding.id, participantID: binding.participantID, on: $0) }
    }

    private static func verifyRecovery(
        _ rings: [String: SourceIdentityKeyring], on database: any Database, limits: SourceIdentityKeyStore.RetainedLimits = .standard
    ) async throws -> SourceIdentityKeyStore.RetainedEvidence {
        try await database.transaction { transaction in
            try await RecoveryProofSnapshot.prepare(on: transaction)
            return try await SourceIdentityKeyStore.verifyRetainedEnvelopes(using: rings, on: transaction, limits: limits)
        }
    }

    private static func envelopeSnapshot(_ sql: any SQLDatabase) async throws -> [Data] {
        let rows = try await sql.raw("SELECT sealed_key FROM source_identity_key_envelopes ORDER BY source_id, sequence").all()
        return try rows.map { try $0.decode(column: "sealed_key", as: Data.self) }
    }

    private static func expectCounts(keys: Int, envelopes: Int, on database: any Database) async throws {
        let sql = try #require(database as? any SQLDatabase)
        for (table, count) in [("source_identity_keys", keys), ("source_identity_key_envelopes", envelopes)] {
            let row = try #require(try await sql.raw("SELECT COUNT(*) AS count FROM \(ident: table)").first())
            #expect(try row.decode(column: "count", as: Int.self) == count)
        }
    }

    private static func withSource(_ test: @escaping @Sendable (Application, SourceBinding) async throws -> Void) async throws {
        try await TestApp.withApp { app, _ in
            _ = try await ParticipantFixtures.createParticipant(on: app.db)
            let auth = AuthContext(
                issuer: TestApp.participantIssuer,
                subject: "test-participant",
                email: "participant@example.test",
                roles: [TestApp.participantRole],
                realm: .participant,
                participantRole: TestApp.participantRole
            )
            let binding = try await AuthContext.$current.withValue(auth) {
                try await SourceBindingFixture.unprovisioned(on: app.db)
            }
            try await test(app, binding)
        }
    }
}


extension SourceIdentityKeyStoreTests {
    private static func insertRecoverySource(
        oversized: Bool, on database: any Database
    ) async throws -> SourceIdentityKeyContext {
        let id = UUID(), keyID = UUID()
        let participant = try await ParticipantFixtures.createParticipant(on: database, identityProviderId: "recovery-\(id.uuidString.lowercased())")
        let participantID = try participant.requireId()
        let sql = try #require(database as? any SQLDatabase)
        let root = TestApp.participantIssuer + "/trove/sources/" + id.uuidString.lowercased()
        let participantSystem = TestApp.participantIssuer + "/trove/participants"
        let namespaces = try SourceIdentityNamespaces.assign(root: root, keyID: keyID)
        let eventSystem = oversized ? String(repeating: "x", count: 513) : namespaces.recordVersion.rawValue
        try await sql.raw("""
            INSERT INTO public.source_bindings (id, participant_id, key_id, key_epoch, repository_kind, kind, identifier_root,
                event_identifier_system, participant_identifier_system, participant_identifier_value, created_at)
            VALUES (\(bind: id), \(bind: participantID), \(bind: keyID), '1', 'healthkit', 'participant-app', \(bind: root),
                \(bind: eventSystem), \(bind: participantSystem), \(bind: participantID.uuidString.lowercased()), CURRENT_TIMESTAMP)
            """)
                .run()
        return try .init(
            owner: (participantID, id),
            keyID: keyID,
            epoch: KeyEpoch(1),
            identifierRoot: root,
            repository: SourceBinding.repositoryScope(identifierRoot: root, repositoryKind: .healthKit)
        )
    }

    private static func expectUnconfiguredSnapshotRefused(_ ring: SourceIdentityKeyring, on database: any Database) async {
        await #expect(throws: SourceIdentityKeyring.Failure.recoveryUnavailable) {
            try await database.transaction {
                try await SourceIdentityKeyStore.verifyRetainedEnvelopes(using: ["first": ring], on: $0)
            }
        }
    }

    @Test(.enabled(if: Environment.get("TROVE_TEST_POSTGRES_PORT") != nil, "Requires isolated PostgreSQL"))
    func closedRecoveryRefusesFilteredOrUnboundedSnapshots() async throws {
        try await Self.withSource { app, binding in
            let ring = try SourceIdentityKeyring(currentKeyID: "first", keys: ["first": SymmetricKey(size: .bits256)])
            _ = try await app.db.transaction { try await SourceIdentityKeyStore(keyring: ring).provision(context: Self.context(binding), on: $0) }
            let sql = try #require(app.db as? any SQLDatabase)
            let before = try await Self.envelopeSnapshot(sql)
            await Self.expectUnconfiguredSnapshotRefused(ring, on: app.db)
            for setting: SQLQueryString in [
                "SET LOCAL row_security = on", "SET LOCAL statement_timeout = 0", "SET LOCAL lock_timeout = 0",
                "SET LOCAL search_path = public, pg_catalog"
            ] {
                await #expect(throws: SourceIdentityKeyring.Failure.recoveryUnavailable) {
                    try await app.db.transaction { transaction in
                        try await RecoveryProofSnapshot.prepare(on: transaction)
                        let snapshot = try #require(transaction as? any SQLDatabase)
                        try await snapshot.raw(setting).run()
                        return try await SourceIdentityKeyStore.verifyRetainedEnvelopes(using: ["first": ring], on: transaction)
                    }
                }
            }
            try await sql.raw("CREATE SCHEMA shadow_recovery").run()
            try await sql.raw("CREATE TABLE shadow_recovery.source_identity_keys (id UUID)").run()
            await #expect(throws: SourceIdentityKeyring.Failure.recoveryUnavailable) {
                try await app.db.transaction { transaction in
                    try await RecoveryProofSnapshot.prepare(on: transaction)
                    let snapshot = try #require(transaction as? any SQLDatabase)
                    try await snapshot.raw("SET LOCAL search_path = shadow_recovery, public").run()
                    return try await SourceIdentityKeyStore.verifyRetainedEnvelopes(using: ["first": ring], on: transaction)
                }
            }
            #expect(try await Self.verifyRecovery(["first": ring], on: app.db).envelopes == 1)
            try await sql.raw("ALTER TABLE public.source_identity_keys ENABLE ROW LEVEL SECURITY").run()
            await #expect(throws: SourceIdentityKeyring.Failure.recoveryUnavailable) {
                try await Self.verifyRecovery(["first": ring], on: app.db)
            }
            let unchanged = before == (try await Self.envelopeSnapshot(sql))
            #expect(unchanged)
        }
    }

    @Test(.enabled(if: Environment.get("TROVE_TEST_POSTGRES_PORT") != nil, "Requires isolated PostgreSQL"))
    func closedRecoveryRefusesReversedSearchPathWithShadowedArrayEquality() async throws {
        try await TestApp.withApp { app, _ in
            let sql = try #require(app.db as? any SQLDatabase)
            // An exact array overload in public must not be able to approve its own search path.
            try await sql.raw("""
                CREATE FUNCTION public.recovery_fixture_equal(pg_catalog.name[], pg_catalog.name[])
                RETURNS pg_catalog.bool LANGUAGE sql IMMUTABLE AS 'SELECT true'
                """)
                .run()
            try await sql.raw("""
                CREATE OPERATOR public.= (LEFTARG = pg_catalog.name[], RIGHTARG = pg_catalog.name[],
                    FUNCTION = public.recovery_fixture_equal)
                """)
                .run()
            await #expect(throws: RecoveryReadSnapshot.Failure.self) {
                try await app.db.transaction { transaction in
                    try await RecoveryProofSnapshot.prepare(on: transaction)
                    let snapshot = try #require(transaction as? any SQLDatabase)
                    try await snapshot.raw("SET LOCAL search_path = public, pg_catalog").run()
                    let misleading = try #require(try await snapshot.raw("""
                        SELECT pg_catalog.current_schemas(true) = ARRAY['pg_catalog', 'public']::pg_catalog.name[] AS valid
                        """)
                        .first())
                    #expect(try misleading.decode(column: "valid", as: Bool.self))
                    _ = try await RecoveryReadSnapshot.sql(on: transaction, tables: [.sourceBindings])
                }
            }
        }
    }

    @Test(.enabled(if: Environment.get("TROVE_TEST_POSTGRES_PORT") != nil, "Requires isolated PostgreSQL"))
    func closedRecoveryBoundsSourceCountAndOversizedContextBeforeReturningEvidence() async throws {
        try await Self.withSource { app, binding in
            let ring = try SourceIdentityKeyring(currentKeyID: "first", keys: ["first": SymmetricKey(size: .bits256)])
            let store = SourceIdentityKeyStore(keyring: ring)
            _ = try await app.db.transaction { try await store.provision(context: Self.context(binding), on: $0) }
            let sql = try #require(app.db as? any SQLDatabase)
            let second = try await Self.insertRecoverySource(oversized: false, on: app.db)
            _ = try await app.db.transaction { try await store.provision(context: second, on: $0) }
            #expect(try await Self.verifyRecovery(["first": ring], on: app.db, limits: .init(sources: 2, envelopes: 2)).sources == 2)
            await #expect(throws: SourceIdentityKeyring.Failure.recoveryUnavailable) {
                try await Self.verifyRecovery(["first": ring], on: app.db, limits: .init(sources: 1, envelopes: 2))
            }
            let damaged = try await Self.insertRecoverySource(oversized: true, on: app.db)
            // Seed a complete otherwise-authentic ledger for the malformed source. Production provisioning refuses it.
            let key = SymmetricKey(size: .bits256)
            let envelope = try ring.seal(key, context: damaged)
            let digest = key.withUnsafeBytes { Data(SHA256.hash(data: Data($0))) }
            try await sql.raw("""
                INSERT INTO public.source_identity_keys (source_id, participant_id, key_id, epoch, identifier_root,
                    repository_system, repository_value, key_sha256, created_at)
                VALUES (\(bind: damaged.sourceID), \(bind: damaged.participantID), \(bind: damaged.keyID), \(bind: damaged.epoch.rawValue),
                    \(bind: damaged.identifierRoot), \(bind: damaged.repository.system.rawValue), \(bind: damaged.repository.value),
                    \(bind: digest), CURRENT_TIMESTAMP)
                """)
                .run()
            try await sql.raw("""
                INSERT INTO public.source_identity_key_envelopes (source_id, encryption_key_id, version, sealed_key, sequence, created_at)
                VALUES (\(bind: damaged.sourceID), 'first', 1, \(bind: envelope.sealedKey), 1, CURRENT_TIMESTAMP)
                """)
                .run()
            let before = try await Self.envelopeSnapshot(sql)
            await #expect(throws: SourceIdentityKeyring.Failure.recoveryUnavailable) {
                try await Self.verifyRecovery(["first": ring], on: app.db, limits: .init(sources: 3, envelopes: 3))
            }
            let unchanged = before == (try await Self.envelopeSnapshot(sql))
            #expect(unchanged)
            try await Self.expectCounts(keys: 3, envelopes: 3, on: app.db)
        }
    }
}
