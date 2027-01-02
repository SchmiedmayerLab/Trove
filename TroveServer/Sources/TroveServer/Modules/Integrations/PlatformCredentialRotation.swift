// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit
import Synchronization


/// Writes one sealed provider version and activates it only under fresh platform authority.
struct PlatformCredentialRotation: Sendable {
    struct Binding: Sendable {
        let credentialID: UUID
        let versionID: UUID
        let target: IntegrationCredentialRepository.Target
        /// The credential whose key a new version carries. The version records it, so later steps do not need it.
        var carriedFrom: UUID?

        func requestBinding(resource: String, expectedVersionID: UUID?) throws -> Data {
            try JSONEncoder().encode([
                "trove-platform-integration-credential-rotation-v1",
                credentialID.uuidString.lowercased(), versionID.uuidString.lowercased(),
                target.adapter, target.target, target.revision, target.operation, resource,
                expectedVersionID?.uuidString.lowercased() ?? "-"
            ])
        }

        func authenticatedData(resource: String, keyID: String) throws -> Data {
            try JSONEncoder().encode([
                "trove-platform-integration-credential-v1",
                credentialID.uuidString.lowercased(), versionID.uuidString.lowercased(),
                target.adapter, target.target, target.revision, target.operation, resource, keyID
            ])
        }
    }

    private enum RotationAvailability: Sendable {
        case completed
        case available(ownedARN: String?)
    }

    private enum DispatchResult: Sendable {
        case aborted
        case uncertain
        case confirmed(ManagedCredentialVault.Reference)
    }

    let database: any Database
    let vault: ManagedCredentialVault
    let lockReviewedTarget: @Sendable (IntegrationCredentialRepository.Target, any Database) async throws -> Void
    let prepareAuthority: IntegrationCredentialRepository.RefreshPlatformAuthority

    private static func requireAvailable(_ binding: Binding, expectedVersionID: UUID?, on sql: any SQLDatabase) async throws {
        try await requireActiveVersion(binding, expectedVersionID: expectedVersionID, on: sql)
        let occupied = try await sql.raw("""
            SELECT id FROM integration_credential_versions
            WHERE id = \(bind: binding.versionID)
                OR (credential_id = \(bind: binding.credentialID) AND state IN ('dispatching', 'uncertain', 'confirmed'))
            """)
            .first()
        guard occupied == nil else { throw IntegrationCredentialRepository.Failure.unavailable }
    }

    private static func requireActiveVersion(_ binding: Binding, expectedVersionID: UUID?, on sql: any SQLDatabase) async throws {
        let active = try await sql.raw("""
            SELECT id FROM integration_credential_versions WHERE credential_id = \(bind: binding.credentialID) AND state = 'active'
            """)
            .first()
        guard try active?.decode(column: "id", as: UUID.self) == expectedVersionID else {
            throw IntegrationCredentialRepository.Failure.unavailable
        }
    }

    private static func activate(
        _ binding: Binding,
        expectedVersionID: UUID?,
        on sql: any SQLDatabase,
        transaction: any Database,
        authorize: IntegrationCredentialRepository.PlatformAuthority
    ) async throws {
        try await requireActiveVersion(binding, expectedVersionID: expectedVersionID, on: sql)
        let receipt = try await AuditRepository.recordMutation(.init(
            context: authorize(),
            action: .platformIntegrationCredentialActivated,
            scope: .platform,
            target: .init(id: binding.credentialID, version: binding.versionID.uuidString.lowercased())
        ), on: transaction)
        if let expectedVersionID {
            // The database promotes the receipt's confirmed replacement as part of retiring the current version.
            try await sql.raw("""
                UPDATE integration_credential_versions SET state = 'retired', retirement_audit_id = \(bind: receipt.id)
                WHERE id = \(bind: expectedVersionID) AND credential_id = \(bind: binding.credentialID) AND state = 'active'
                """)
                .run()
        } else {
            try await sql.raw("""
                UPDATE integration_credential_versions SET state = 'active', activation_audit_id = \(bind: receipt.id)
                WHERE id = \(bind: binding.versionID) AND credential_id = \(bind: binding.credentialID) AND state = 'confirmed'
                """)
                .run()
        }
        try await requireActiveVersion(binding, expectedVersionID: binding.versionID, on: sql)
    }
}


extension PlatformCredentialRotation {
    func rotate(
        _ credential: Data, binding: Binding, expectedVersionID: UUID?, validate: @Sendable (Data) throws -> Void
    ) async throws -> UUID {
        guard !database.inTransaction else { throw IntegrationCredentialRepository.Failure.unavailable }
        try validate(credential)
        let requestBinding = try binding.requestBinding(resource: vault.resource.name, expectedVersionID: expectedVersionID)
        let availability = try await authorized(binding) { sql, _, _ -> RotationAvailability in
            if try await matchesCompletedRotation(
                binding, expectedVersionID: expectedVersionID, credential: credential, requestBinding: requestBinding, on: sql
            ) {
                return .completed
            }
            try await Self.requireAvailable(binding, expectedVersionID: expectedVersionID, on: sql)
            return .available(ownedARN: try await ownedSecretARN(binding.credentialID, on: sql))
        }
        guard case .available(let ownedARN) = availability else {
            return binding.versionID
        }
        let tag = try vault.tagRequest(credential: credential, binding: requestBinding)
        let start = try await vault.prepareAdd(credential, attemptID: binding.versionID, ownedSecretARN: ownedARN) { keyID in
            try binding.authenticatedData(resource: vault.resource.name, keyID: keyID)
        }
        let reserved = try await authorized(binding) { sql, _, _ in
            if try await matchesCompletedRotation(
                binding, expectedVersionID: expectedVersionID, credential: credential, requestBinding: requestBinding, on: sql
            ) {
                return false
            }
            try await Self.requireAvailable(binding, expectedVersionID: expectedVersionID, on: sql)
            guard try await ManagedCredentialVault.Reference.sameARN(ownedSecretARN(binding.credentialID, on: sql), ownedARN) else {
                throw IntegrationCredentialRepository.Failure.unavailable
            }
            // The serving login may not write the column, so only the schema owner records a carried key.
            let carriedColumn: SQLQueryString = binding.carriedFrom == nil ? "" : ", carried_from_credential_id"
            let carriedValue: SQLQueryString = if let source = binding.carriedFrom { ", \(bind: source)" } else { "" }
            try await sql.raw("""
                INSERT INTO integration_credential_versions (id, credential_id, secret_resource, state, key_id, credential_mac\(carriedColumn))
                VALUES (\(bind: binding.versionID), \(bind: binding.credentialID), \(bind: vault.resource.name), 'dispatching',
                    \(bind: tag.keyID), \(bind: tag.code)\(carriedValue))
                """)
                .run()
            return true
        }
        guard reserved else {
            return binding.versionID
        }

        let reference = try await dispatch(binding, expectedVersionID: expectedVersionID, start: start)
        try await Task { try await recordAttempt(binding, result: .confirmed(reference)) }.value
        try Task.checkCancellation()
        return try await activateConfirmed(binding, expectedVersionID: expectedVersionID)
    }

    /// Settles a confirmed attempt without sending another provider write.
    func activateConfirmed(_ binding: Binding, expectedVersionID: UUID?) async throws -> UUID {
        guard !database.inTransaction else { throw IntegrationCredentialRepository.Failure.unavailable }
        return try await authorized(binding) { sql, transaction, authorize in
            guard let receipt = try await versionReceipt(binding, on: sql) else { throw IntegrationCredentialRepository.Failure.unavailable }
            if try completed(receipt, expectedVersionID: expectedVersionID) {
                return binding.versionID
            }
            guard try receipt.decode(column: "state", as: String.self) == "confirmed" else {
                throw IntegrationCredentialRepository.Failure.unavailable
            }
            try await Self.activate(binding, expectedVersionID: expectedVersionID, on: sql, transaction: transaction, authorize: authorize)
            return binding.versionID
        }
    }

    /// Locates the version that a first write created. The request is handed over under the locks of each later step.
    func locateFirstWrite(_ binding: Binding) async throws -> ManagedCredentialVault.Reference? {
        guard !database.inTransaction else { throw IntegrationCredentialRepository.Failure.unavailable }
        return try await vault.locateFirstWrite(binding.versionID) { submit in
            try await authorized(binding) { _, _, authorize in
                _ = try authorize()
                try submit()
            }
        }
    }

    /// Reconciles a lost provider response by reading an exact version and verifying its original binding.
    /// AWS recovery reads require a full ARN from a previously recorded provider receipt, except for the first write of a
    /// credential, which no receipt precedes: `firstWrite` accepts the ARN that the vault located for the attempt when
    /// the credential owns no ARN yet.
    func recover(
        _ binding: Binding, reference: ManagedCredentialVault.Reference, expectedVersionID: UUID?, firstWrite: Bool = false
    ) async throws -> UUID {
        guard !database.inTransaction, reference.resource.utf8.elementsEqual(vault.resource.name.utf8),
              !vault.resource.name.hasPrefix("aws-secrets-manager/")
                || reference.version.utf8.elementsEqual(binding.versionID.uuidString.lowercased().utf8) else {
            throw IntegrationCredentialRepository.Failure.unavailable
        }
        let needsRead = try await authorized(binding) { sql, _, _ in
            try await needsRecovery(binding, reference: reference, expectedVersionID: expectedVersionID, firstWrite: firstWrite, on: sql)
        }
        if needsRead {
            _ = try await vault.access(reference) { keyID in
                try binding.authenticatedData(resource: reference.resource, keyID: keyID)
            } authorize: { submit in
                try await authorized(binding) { sql, _, authorize in
                    let needed = try await needsRecovery(
                        binding, reference: reference, expectedVersionID: expectedVersionID, firstWrite: firstWrite, on: sql
                    )
                    guard needed else {
                        throw IntegrationCredentialRepository.Failure.unavailable
                    }
                    _ = try authorize()
                    try submit()
                }
            }
            try await authorized(binding) { sql, _, _ in
                if try await needsRecovery(binding, reference: reference, expectedVersionID: expectedVersionID, firstWrite: firstWrite, on: sql) {
                    try await updateAttempt(binding, result: .confirmed(reference), on: sql, reconciling: true)
                }
            }
        }
        return try await activateConfirmed(binding, expectedVersionID: expectedVersionID)
    }
}


extension PlatformCredentialRotation {
    private func dispatch(
        _ binding: Binding, expectedVersionID: UUID?, start: @escaping ManagedCredentialVault.Start<ManagedCredentialVault.Reference>
    ) async throws -> ManagedCredentialVault.Reference {
        let enteredStart = Mutex(false)
        do {
            return try await ManagedCredentialVault.dispatch({
                // Even a thrown start may have handed the request to the provider.
                enteredStart.withLock { $0 = true }
                return try start()
            }) { submit in
                try await authorized(binding) { sql, _, authorize in
                    try await Self.requireActiveVersion(binding, expectedVersionID: expectedVersionID, on: sql)
                    let pending = try await sql.raw("""
                        SELECT id FROM integration_credential_versions
                        WHERE id = \(bind: binding.versionID) AND credential_id = \(bind: binding.credentialID)
                            AND secret_resource = \(bind: vault.resource.name) AND state = 'dispatching'
                        """)
                        .first()
                    guard pending != nil else { throw IntegrationCredentialRepository.Failure.unavailable }
                    _ = try authorize()
                    try submit()
                }
            }
        } catch {
            if case ManagedCredentialVault.Failure.rejected = error {
                // The provider refused the request, so nothing was written and a later attempt may write.
                try await Task { try await recordAttempt(binding, result: .aborted) }.value
                throw error
            }
            if enteredStart.withLock({ $0 }) {
                try await Task { try await recordAttempt(binding, result: .uncertain) }.value
                throw ManagedCredentialVault.Failure.writeUnconfirmed
            }
            try await Task { try await recordAttempt(binding, result: .aborted) }.value
            try Task.checkCancellation()
            throw error
        }
    }

    private func authorized<Result: Sendable>(
        _ binding: Binding,
        perform: @escaping @Sendable (any SQLDatabase, any Database, IntegrationCredentialRepository.PlatformAuthority) async throws -> Result
    ) async throws -> Result {
        let cancelled = Mutex(false)
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await database.transaction { transaction in
                try await lockReviewedTarget(binding.target, transaction)
                try await IntegrationCredentialRepository.lockCarriedSource(
                    binding.carriedFrom, versionID: binding.versionID, on: transaction
                )
                let sql = try await IntegrationCredentialRepository.lockPlatformCredential(
                    binding.credentialID, target: binding.target, on: transaction
                )
                // Fluent can wait on a separate task. Check both that task and the caller.
                let checkCancellation: @Sendable () throws -> Void = {
                    try Task.checkCancellation()
                    guard !cancelled.withLock({ $0 }) else { throw CancellationError() }
                }
                try checkCancellation()
                let currentActor = try await prepareAuthority()
                let authorize: IntegrationCredentialRepository.PlatformAuthority = {
                    try checkCancellation()
                    return try currentActor()
                }
                _ = try authorize()
                let result = try await perform(sql, transaction, authorize)
                _ = try authorize()
                return result
            }
        } onCancel: {
            cancelled.withLock { $0 = true }
        }
    }

    private func ownedSecretARN(_ credentialID: UUID, on sql: any SQLDatabase) async throws -> String? {
        let rows = try await sql.raw("""
            SELECT DISTINCT secret_resource, secret_arn FROM integration_credential_versions
            WHERE credential_id = \(bind: credentialID) AND secret_arn IS NOT NULL
            LIMIT 2
            """)
            .all()
        guard rows.count <= 1 else { throw IntegrationCredentialRepository.Failure.unavailable }
        guard let row = rows.first else {
            return nil
        }
        let storedResource = try row.decode(column: "secret_resource", as: String.self)
        guard storedResource.utf8.elementsEqual(vault.resource.name.utf8) else { throw IntegrationCredentialRepository.Failure.unavailable }
        return try row.decode(column: "secret_arn", as: String.self)
    }

    private func requireOwnedARN(
        _ reference: ManagedCredentialVault.Reference, binding: Binding, on sql: any SQLDatabase, required: Bool = false
    ) async throws {
        let owned = try await ownedSecretARN(binding.credentialID, on: sql)
        guard !required || owned != nil,
              owned == nil || ManagedCredentialVault.Reference.sameARN(owned, reference.secretARN) else {
            throw IntegrationCredentialRepository.Failure.unavailable
        }
    }

    private func recordAttempt(_ binding: Binding, result: DispatchResult) async throws {
        try await database.transaction { transaction in
            let sql = try await IntegrationCredentialRepository.lockPlatformCredential(
                binding.credentialID, target: binding.target, on: transaction, includeRevoked: true
            )
            try await updateAttempt(binding, result: result, on: sql)
        }
    }

    private func updateAttempt(
        _ binding: Binding, result: DispatchResult, on sql: any SQLDatabase, reconciling: Bool = false
    ) async throws {
        if case .confirmed(let reference) = result {
            try await requireOwnedARN(reference, binding: binding, on: sql)
        }
        let (state, receipt): (String, ManagedCredentialVault.Reference?) = switch result {
        case .aborted: ("aborted", nil)
        case .uncertain: ("uncertain", nil)
        case .confirmed(let reference): ("confirmed", reference)
        }
        let updated = try await sql.raw("""
            UPDATE integration_credential_versions SET state = \(bind: state), secret_version = \(bind: receipt?.version), secret_arn = \(bind: receipt?.secretARN)
            WHERE id = \(bind: binding.versionID) AND credential_id = \(bind: binding.credentialID)
                AND secret_resource = \(bind: vault.resource.name)
                AND (state = 'dispatching' OR (\(bind: reconciling) AND state = 'uncertain'))
            RETURNING id
            """)
            .first()
        guard updated != nil else { throw ManagedCredentialVault.Failure.writeUnconfirmed }
    }
}


extension PlatformCredentialRotation {
    private func versionReceipt(_ binding: Binding, on sql: any SQLDatabase) async throws -> (any SQLRow)? {
        try await sql.raw("""
            SELECT version.state, version.key_id, version.credential_mac, predecessor.id AS predecessor_id
            FROM integration_credential_versions AS version
            LEFT JOIN integration_credential_versions AS predecessor ON predecessor.credential_id = version.credential_id
                AND predecessor.retirement_audit_id = version.activation_audit_id
            WHERE version.id = \(bind: binding.versionID) AND version.credential_id = \(bind: binding.credentialID)
                AND version.secret_resource = \(bind: vault.resource.name)
            """)
            .first()
    }

    private func completed(_ receipt: any SQLRow, expectedVersionID: UUID?) throws -> Bool {
        let state = try receipt.decode(column: "state", as: String.self)
        guard state == "active" || state == "retired" else {
            return false
        }
        // A replacement and its predecessor share one activation/retirement audit.
        guard try receipt.decode(column: "predecessor_id", as: UUID?.self) == expectedVersionID else {
            throw ServerError.conflict("Credential version predecessor changed")
        }
        return true
    }

    private func matchesCompletedRotation(
        _ binding: Binding, expectedVersionID: UUID?, credential: Data, requestBinding: Data, on sql: any SQLDatabase
    ) async throws -> Bool {
        guard let receipt = try await versionReceipt(binding, on: sql),
              try completed(receipt, expectedVersionID: expectedVersionID) else {
            return false
        }
        guard let keyID = try receipt.decode(column: "key_id", as: String?.self),
              let code = try receipt.decode(column: "credential_mac", as: Data?.self),
              try vault.matchesRequest(.init(keyID: keyID, code: code), credential: credential, binding: requestBinding) else {
            throw ServerError.conflict("Credential version was used with different content")
        }
        return true
    }

    private func needsRecovery(
        _ binding: Binding, reference: ManagedCredentialVault.Reference, expectedVersionID: UUID?, firstWrite: Bool, on sql: any SQLDatabase
    ) async throws -> Bool {
        let row = try await sql.raw("""
            SELECT state, secret_version, secret_arn FROM integration_credential_versions
            WHERE id = \(bind: binding.versionID) AND credential_id = \(bind: binding.credentialID)
                AND secret_resource = \(bind: vault.resource.name)
            """)
            .first()
        guard let row else { throw IntegrationCredentialRepository.Failure.unavailable }
        let state = try row.decode(column: "state", as: String.self)
        if ["confirmed", "active", "retired"].contains(state) {
            let stored = try row.decode(column: "secret_version", as: String.self)
            let arn = try row.decode(column: "secret_arn", as: String?.self)
            guard stored.utf8.elementsEqual(reference.version.utf8),
                  ManagedCredentialVault.Reference.sameARN(arn, reference.secretARN) else {
                throw IntegrationCredentialRepository.Failure.unavailable
            }
            return false
        }
        guard state == "dispatching" || state == "uncertain" else { throw IntegrationCredentialRepository.Failure.unavailable }
        try await Self.requireActiveVersion(binding, expectedVersionID: expectedVersionID, on: sql)
        if firstWrite {
            guard expectedVersionID == nil, reference.secretARN != nil,
                  try await ownedSecretARN(binding.credentialID, on: sql) == nil else {
                throw IntegrationCredentialRepository.Failure.unavailable
            }
        } else {
            try await requireOwnedARN(
                reference, binding: binding, on: sql, required: vault.resource.name.hasPrefix("aws-secrets-manager/")
            )
        }
        return true
    }
}
