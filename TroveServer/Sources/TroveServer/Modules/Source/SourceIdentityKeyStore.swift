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


/// Internal storage boundary. Callers must verify the account and installation,
/// and commit the required audit event in the same transaction before disclosing recovered key material.
/// Source-row locks serialize recovery, encryption rotation and source revocation.
struct SourceIdentityKeyStore: Sendable {
    struct Recovered: Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
        let context: SourceIdentityKeyContext
        let key: SymmetricKey

        var description: String { "RecoveredSourceIdentity(redacted)" }
        var debugDescription: String { description }
        var customMirror: Mirror { Mirror(self, children: EmptyCollection<(label: String?, value: Any)>()) }
    }

    let keyring: SourceIdentityKeyring

    /// Only initial source creation may call this operation. A duplicate identity fails instead of replacing a key.
    func provision(context: SourceIdentityKeyContext, on transaction: any Database) async throws -> Recovered {
        let sql = try Self.sql(transaction)
        let binding = try await Self.binding(sourceID: context.sourceID, participantID: context.participantID, on: sql)
        guard context.identifierRoot == binding.identifierRoot, context.keyID == binding.keyID, context.epoch == binding.keyEpoch,
              context.repository == (try binding.repositoryScope) else {
            throw SourceIdentityKeyring.Failure.invalidContext
        }
        let key = SymmetricKey(size: .bits256)
        let envelope = try keyring.seal(key, context: context)
        let digest = key.withUnsafeBytes { Data(SHA256.hash(data: Data($0))) }
        try await sql.raw("""
            INSERT INTO source_identity_keys (
                source_id, participant_id, key_id, epoch, identifier_root, repository_system, repository_value, key_sha256, created_at
            ) VALUES (
                \(bind: context.sourceID), \(bind: context.participantID), \(bind: context.keyID), \(bind: context.epoch.rawValue),
                \(bind: context.identifierRoot), \(bind: context.repository.system.rawValue), \(bind: context.repository.value),
                \(bind: digest), \(bind: Date())
            )
            """)
            .run()
        try await Self.append(envelope, sourceID: context.sourceID, sequence: 1, on: sql)
        return Recovered(context: context, key: key)
    }

    /// Missing, corrupt or undecryptable persisted state is an explicit recovery failure, never permission to provision.
    /// Retain the old envelope when rewrapping; the immutable key digest checks identity continuity across encryption-key retirement.
    func recover(sourceID: UUID, participantID: UUID, on transaction: any Database) async throws -> Recovered {
        let sql = try Self.sql(transaction)
        let binding = try await Self.binding(sourceID: sourceID, participantID: participantID, on: sql)
        guard let row = try await sql.raw("SELECT * FROM source_identity_keys WHERE source_id = \(bind: sourceID)").first() else {
            throw SourceIdentityKeyring.Failure.recoveryUnavailable
        }
        let context = try Self.context(row: row, binding: binding.keyContext)
        guard let stored = try await sql.raw("""
            SELECT * FROM source_identity_key_envelopes WHERE source_id = \(bind: sourceID)
            ORDER BY sequence DESC LIMIT 1
            """)
            .first() else { throw SourceIdentityKeyring.Failure.recoveryUnavailable }
        let envelope = try Self.envelope(row: stored)
        let key = try Self.authenticate(envelope, context: context, digest: row.decode(column: "key_sha256", as: Data.self), keyring: keyring)
        if envelope.encryptionKeyID != keyring.currentKeyID {
            let sequence = try stored.decode(column: "sequence", as: Int64.self)
            guard sequence > 0, sequence < Int64.max else { throw SourceIdentityKeyring.Failure.recoveryUnavailable }
            let replacement = try keyring.rewrap(envelope, context: context)
            try await Self.append(replacement, sourceID: sourceID, sequence: sequence + 1, on: sql)
        }
        return Recovered(context: context, key: key)
    }
}


extension SourceIdentityKeyStore {
    private static func sql(_ transaction: any Database) throws -> any SQLDatabase {
        guard transaction.inTransaction else { throw AuditError.transactionRequired }
        guard let sql = transaction as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
        return sql
    }

    private static func binding(sourceID: UUID, participantID: UUID, on sql: any SQLDatabase) async throws -> SourceBinding {
        guard let row = try await sql.raw("""
            UPDATE source_bindings SET revoked_at = revoked_at
            WHERE id = \(bind: sourceID) AND participant_id = \(bind: participantID) AND revoked_at IS NULL RETURNING *
            """)
            .first() else { throw SourceIdentityKeyring.Failure.recoveryUnavailable }
        let source = try SourceBinding(row: row)
        if source.kind == .participantApp {
            guard let database = sql as? any Database else { throw AuditError.unsupportedDatabase }
            try await RecoverySourceRetirement.requireActive(source, on: database)
        }
        return source
    }

    private static func context(row: any SQLRow, binding: SourceIdentityKeyContext) throws -> SourceIdentityKeyContext {
        let context = try SourceIdentityKeyContext(
            owner: (row.decode(column: "participant_id", as: UUID.self), row.decode(column: "source_id", as: UUID.self)),
            keyID: row.decode(column: "key_id", as: UUID.self),
            epoch: KeyEpoch(row.decode(column: "epoch", as: String.self)),
            identifierRoot: row.decode(column: "identifier_root", as: String.self),
            repository: BusinessIdentifier(
                system: IdentifierSystem(row.decode(column: "repository_system", as: String.self)),
                value: row.decode(column: "repository_value", as: String.self)
            )
        )
        guard context.participantID == binding.participantID, context.sourceID == binding.sourceID,
              context.keyID == binding.keyID, context.epoch == binding.epoch,
              context.identifierRoot == binding.identifierRoot, context.repository == binding.repository else {
            throw SourceIdentityKeyring.Failure.recoveryUnavailable
        }
        return context
    }

    private static func envelope(row: any SQLRow) throws -> SourceIdentityKeyring.Envelope {
        try .init(
            version: row.decode(column: "version", as: Int.self),
            encryptionKeyID: row.decode(column: "encryption_key_id", as: String.self),
            sealedKey: row.decode(column: "sealed_key", as: Data.self)
        )
    }

    private static func authenticate(
        _ envelope: SourceIdentityKeyring.Envelope, context: SourceIdentityKeyContext, digest: Data, keyring: SourceIdentityKeyring
    ) throws -> SymmetricKey {
        let key = try keyring.open(envelope, context: context)
        let actual = key.withUnsafeBytes { Data(SHA256.hash(data: Data($0))) }
        guard actual == digest else { throw SourceIdentityKeyring.Failure.recoveryUnavailable }
        return key
    }

    private static func append(_ envelope: SourceIdentityKeyring.Envelope, sourceID: UUID, sequence: Int64, on sql: any SQLDatabase) async throws {
        try await sql.raw("""
            INSERT INTO source_identity_key_envelopes (source_id, encryption_key_id, version, sealed_key, sequence, created_at)
            VALUES (\(bind: sourceID), \(bind: envelope.encryptionKeyID), \(bind: envelope.version), \(bind: envelope.sealedKey),
                \(bind: sequence), \(bind: Date()))
            """)
            .run()
    }
}


extension SourceIdentityKeyStore {
    /// Counts of authenticated rows only. No identities, key IDs, ciphertext or plaintext leave the verifier.
    struct RetainedEvidence: Sendable, Equatable {
        let sources: Int
        let envelopes: Int
        let encryptionKeys: Int
    }

    struct RetainedLimits: Sendable {
        static let standard = Self(sources: 10_000, envelopes: 80_000)

        let sources: Int
        let envelopes: Int
    }

    /// Internal recovery verification for a fenced, independently identified recovered database. The caller supplies
    /// the exact independently verified protected keyring version for each required encryption key ID. A keyring may
    /// appear under more than one ID, or different historical versions may be used. Every retained source, including
    /// revoked sources, and every append-only envelope must authenticate. This path never locks through an UPDATE,
    /// provisions, discloses or rewraps. A successful result cannot authorize serving or establish external version custody.
    static func verifyRetainedEnvelopes(
        using keyrings: [String: SourceIdentityKeyring], on transaction: any Database, limits: RetainedLimits = .standard
    ) async throws -> RetainedEvidence {
        do {
            guard (1...RetainedLimits.standard.sources).contains(limits.sources),
                  (1...RetainedLimits.standard.envelopes).contains(limits.envelopes) else {
                throw SourceIdentityKeyring.Failure.recoveryUnavailable
            }
            let sql = try await RecoveryReadSnapshot.sql(on: transaction, tables: [.sourceBindings, .sourceKeys, .sourceEnvelopes])
            return try await verifySnapshot(using: keyrings, limits: limits, on: sql)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // Neither database decoding errors nor crypto diagnostics may leave this boundary.
            throw SourceIdentityKeyring.Failure.recoveryUnavailable
        }
    }

    private static func verifySnapshot(
        using keyrings: [String: SourceIdentityKeyring], limits: RetainedLimits, on sql: any SQLDatabase
    ) async throws -> RetainedEvidence {
        let bindings = try await recoveryBindings(on: sql, limit: limits.sources)
        let identities = try await sql.raw("""
            SELECT source_id, participant_id, key_id,
                CASE WHEN pg_catalog.octet_length(epoch) BETWEEN 1 AND 32 THEN epoch END AS epoch,
                CASE WHEN pg_catalog.octet_length(identifier_root) BETWEEN 1 AND 256 THEN identifier_root END AS identifier_root,
                CASE WHEN pg_catalog.octet_length(repository_system) BETWEEN 1 AND 512 THEN repository_system END AS repository_system,
                CASE WHEN pg_catalog.octet_length(repository_value) BETWEEN 1 AND 256 THEN repository_value END AS repository_value,
                CASE WHEN pg_catalog.octet_length(key_sha256) = 32 THEN key_sha256 END AS key_sha256
            FROM public.source_identity_keys LIMIT \(bind: limits.sources + 1)
            """)
            .all()
        let envelopes = try await sql.raw("""
            SELECT source_id, version, sequence,
                CASE WHEN pg_catalog.octet_length(encryption_key_id) BETWEEN 1 AND 64 THEN encryption_key_id END AS encryption_key_id,
                CASE WHEN pg_catalog.octet_length(sealed_key) = 60 THEN sealed_key END AS sealed_key
            FROM public.source_identity_key_envelopes ORDER BY source_id, sequence LIMIT \(bind: limits.envelopes + 1)
            """)
            .all()
        guard identities.count == bindings.count, envelopes.count <= limits.envelopes, keyrings.count <= limits.envelopes else {
            throw SourceIdentityKeyring.Failure.recoveryUnavailable
        }
        var commitments: [UUID: (context: SourceIdentityKeyContext, digest: Data)] = [:]
        for row in identities {
            let id = try row.decode(column: "source_id", as: UUID.self)
            guard let binding = bindings[id], commitments[id] == nil else {
                throw SourceIdentityKeyring.Failure.recoveryUnavailable
            }
            commitments[id] = (try context(row: row, binding: binding), try row.decode(column: "key_sha256", as: Data.self))
        }
        var sequences: [UUID: Int64] = [:]
        var keysBySource: [UUID: Set<String>] = [:]
        var usedKeys: Set<String> = []
        for row in envelopes {
            try Task.checkCancellation()
            let sourceID = try row.decode(column: "source_id", as: UUID.self)
            let sequence = try row.decode(column: "sequence", as: Int64.self)
            let stored = try envelope(row: row)
            guard let commitment = commitments[sourceID], let ring = keyrings[stored.encryptionKeyID],
                  sequence == sequences[sourceID, default: 0] + 1,
                  keysBySource[sourceID, default: []].insert(stored.encryptionKeyID).inserted else {
                throw SourceIdentityKeyring.Failure.recoveryUnavailable
            }
            _ = try authenticate(stored, context: commitment.context, digest: commitment.digest, keyring: ring)
            sequences[sourceID] = sequence
            usedKeys.insert(stored.encryptionKeyID)
        }
        guard sequences.count == commitments.count, usedKeys == Set(keyrings.keys) else {
            throw SourceIdentityKeyring.Failure.recoveryUnavailable
        }
        return .init(sources: bindings.count, envelopes: envelopes.count, encryptionKeys: usedKeys.count)
    }

    private static func recoveryBindings(on sql: any SQLDatabase, limit: Int) async throws -> [UUID: SourceIdentityKeyContext] {
        let rows = try await sql.raw("""
            SELECT id, participant_id, key_id,
                CASE WHEN pg_catalog.octet_length(key_epoch) BETWEEN 1 AND 32 THEN key_epoch END AS key_epoch,
                CASE WHEN pg_catalog.octet_length(identifier_root) BETWEEN 1 AND 256 THEN identifier_root END AS identifier_root,
                CASE WHEN pg_catalog.octet_length(repository_kind) BETWEEN 1 AND 32 THEN repository_kind END AS repository_kind,
                CASE WHEN pg_catalog.octet_length(event_identifier_system) BETWEEN 1 AND 512
                    THEN event_identifier_system END AS event_identifier_system
            FROM public.source_bindings LIMIT \(bind: limit + 1)
            """)
            .all()
        guard rows.count <= limit else { throw SourceIdentityKeyring.Failure.recoveryUnavailable }
        var bindings: [UUID: SourceIdentityKeyContext] = [:]
        for row in rows {
            let id = try row.decode(column: "id", as: UUID.self)
            let keyID = try row.decode(column: "key_id", as: UUID.self)
            let epoch = try KeyEpoch(row.decode(column: "key_epoch", as: String.self))
            let root = try row.decode(column: "identifier_root", as: String.self)
            let kind = try row.decode(column: "repository_kind", as: SourceRepositoryKind.self)
            let namespaces = try SourceIdentityNamespaces.assign(root: root, keyID: keyID, epoch: epoch)
            guard try namespaces.recordVersion.rawValue.utf8.elementsEqual(row.decode(column: "event_identifier_system", as: String.self).utf8),
                  bindings[id] == nil else { throw SourceIdentityKeyring.Failure.recoveryUnavailable }
            bindings[id] = try .init(
                owner: (row.decode(column: "participant_id", as: UUID.self), id),
                keyID: keyID,
                epoch: epoch,
                identifierRoot: root,
                repository: SourceBinding.repositoryScope(identifierRoot: root, repositoryKind: kind)
            )
        }
        return bindings
    }
}
