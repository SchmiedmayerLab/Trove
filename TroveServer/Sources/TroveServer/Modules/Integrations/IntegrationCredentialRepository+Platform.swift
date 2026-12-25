// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit


extension IntegrationCredentialRepository {
    typealias PlatformAuthority = @Sendable () throws -> AuditEvent.Context
    typealias RefreshPlatformAuthority = @Sendable () async throws -> PlatformAuthority

    struct Assignment: Sendable {
        let id: UUID
        let credentialID: UUID
        let groupID: UUID

        fileprivate var auditBinding: String {
            credentialID.uuidString.lowercased() + "/" + groupID.uuidString.lowercased()
        }
    }

    struct ReviewedVersions: Sendable {
        let active: UUID?
        let pending: UUID?

        fileprivate var auditBinding: String {
            (active?.uuidString.lowercased() ?? "-") + "/" + (pending?.uuidString.lowercased() ?? "-")
        }
    }

    private struct RevocationState: Decodable {
        let revoked: Bool
        let receipt: String?
        let active: UUID?
        let pending: UUID?
    }

    /// The adapter supplies a reviewed target and locks it before registering a custody record.
    static func createPlatformCredential(
        id: UUID, label: String, target: Target, on transaction: any Database, refreshAuthority: RefreshPlatformAuthority
    ) async throws {
        guard transaction.inTransaction, let sql = transaction as? any SQLDatabase else { throw Failure.unavailable }
        let name = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...120).contains(name.utf8.count) else { throw Failure.unavailable }
        try await lockPlatformCredentialIdentity(id, on: sql)
        let registered = try await sql.raw("SELECT id FROM integration_credentials WHERE id = \(bind: id)").first()
        if registered != nil {
            try await verifyPlatformRegistration(id: id, label: name, target: target, on: transaction, refreshAuthority: refreshAuthority)
            return
        }
        let authorize = try await refreshAuthority()
        let event = try await AuditRepository.recordMutation(.init(
            context: authorize(),
            action: .platformIntegrationCredentialCreated,
            scope: .platform,
            target: .init(id: id)
        ), on: transaction)
        try await sql.raw("""
            INSERT INTO integration_credentials (id, adapter, target, target_revision, operation, label, creation_audit_id)
            VALUES (\(bind: id), \(bind: target.adapter), \(bind: target.target), \(bind: target.revision),
                \(bind: target.operation), \(bind: name), \(bind: event.id))
            """)
            .run()
        _ = try authorize()
    }

    private static func verifyPlatformRegistration(
        id: UUID, label: String, target: Target, on transaction: any Database, refreshAuthority: RefreshPlatformAuthority
    ) async throws {
        let sql = try await lockPlatformCredential(id, target: target, on: transaction)
        let row = try await sql.raw("SELECT label FROM integration_credentials WHERE id = \(bind: id)").first()
        let authorize = try await refreshAuthority()
        _ = try authorize()
        guard let row, try row.decode(column: "label", as: String.self).utf8.elementsEqual(label.utf8) else {
            throw Failure.unavailable
        }
    }

    static func revokePlatformCredential(
        id: UUID, target: Target, expected: ReviewedVersions, on transaction: any Database, refreshAuthority: RefreshPlatformAuthority
    ) async throws {
        let sql = try await lockPlatformCredential(id, target: target, on: transaction, includeRevoked: true)
        let state = try await revocationState(id, on: sql)
        let authorize = try await refreshAuthority()
        let actor = try authorize()
        guard let state else { throw Failure.unavailable }
        let conflict = ServerError.conflict("Credential versions changed. Reload before revoking.")
        if state.revoked {
            guard state.receipt == expected.auditBinding else { throw conflict }
            return
        }
        guard state.active == expected.active, state.pending == expected.pending else { throw conflict }
        try await recordRevocation(id, versions: expected, actor: actor, on: transaction, sql: sql)
        try await revokeCarriedKeys(from: id, actor: actor, on: transaction, sql: sql)
        _ = try authorize()
    }

    private static func revocationState(_ id: UUID, on sql: any SQLDatabase) async throws -> RevocationState? {
        try await sql.raw("""
            SELECT credential.revocation_audit_id IS NOT NULL AS revoked,
                audit.target_version AS receipt, active.id AS active, pending.id AS pending
            FROM integration_credentials AS credential
            LEFT JOIN audit_events AS audit ON audit.id = credential.revocation_audit_id
            LEFT JOIN integration_credential_versions AS active ON active.credential_id = credential.id AND active.state = 'active'
            LEFT JOIN integration_credential_versions AS pending
                ON pending.credential_id = credential.id AND pending.state IN ('dispatching', 'uncertain', 'confirmed')
            WHERE credential.id = \(bind: id)
            """)
            .first(decoding: RevocationState.self)
    }

    private static func recordRevocation(
        _ id: UUID, versions: ReviewedVersions, actor: AuditEvent.Context, on transaction: any Database, sql: any SQLDatabase
    ) async throws {
        let event = try await AuditRepository.recordMutation(.init(
            context: actor,
            action: .platformIntegrationCredentialRevoked,
            scope: .platform,
            target: .init(id: id, version: versions.auditBinding)
        ), on: transaction)
        let changed = try await sql.raw("""
            UPDATE integration_credentials SET revocation_audit_id = \(bind: event.id)
            WHERE id = \(bind: id) AND revocation_audit_id IS NULL RETURNING id
            """)
            .first()
        guard changed != nil else { throw Failure.unavailable }
    }

    /// Revokes every credential whose active or pending version carries the key of a revoked one, through all generations.
    /// Each later step on such a version first locks the credential that the key came from, as `lockCarriedSource` does, so
    /// it either precedes this revocation, which then finds the version, or is refused. A version that was replaced since
    /// holds another key and does not count.
    private static func revokeCarriedKeys(
        from source: UUID, actor: AuditEvent.Context, on transaction: any Database, sql: any SQLDatabase
    ) async throws {
        let carried: SQLQueryString = """
            SELECT credential_id FROM integration_credential_versions
            WHERE carried_from_credential_id = \(bind: source) AND state IN ('active', 'dispatching', 'uncertain', 'confirmed')
            """
        let lock: SQLQueryString = sql.dialect.name == "postgresql" ? "FOR UPDATE" : ""
        for id in try await sql.raw("\(carried) ORDER BY credential_id").all(decodingColumn: "credential_id", as: UUID.self) {
            let locked = try await sql.raw("""
                SELECT id FROM integration_credentials WHERE id = \(bind: id) AND revocation_audit_id IS NULL \(lock)
                """)
                .first()
            // An administrator may have replaced the version before the lock was granted.
            let current = try await sql.raw("\(carried) AND credential_id = \(bind: id)").first()
            guard locked != nil, current != nil else {
                continue
            }
            guard let state = try await revocationState(id, on: sql) else { throw Failure.unavailable }
            let versions = ReviewedVersions(active: state.active, pending: state.pending)
            try await recordRevocation(id, versions: versions, actor: actor, on: transaction, sql: sql)
            try await revokeCarriedKeys(from: id, actor: actor, on: transaction, sql: sql)
        }
    }

    /// Locks the credential whose key the version carries and refuses the step when that credential is revoked. The caller
    /// locks the version's own credential afterwards, in the order of a revocation. The version names its source once it
    /// is recorded; before that, the caller does.
    static func lockCarriedSource(_ carriedFrom: UUID?, versionID: UUID, on transaction: any Database) async throws {
        guard transaction.inTransaction, let sql = transaction as? any SQLDatabase else { throw Failure.unavailable }
        try await lockSQLiteCredentialWriter(on: sql)
        let recorded = try await sql.raw("""
            SELECT carried_from_credential_id FROM integration_credential_versions WHERE id = \(bind: versionID)
            """)
            .first()
        let source: UUID? = if let recorded {
            try recorded.decode(column: "carried_from_credential_id", as: UUID?.self)
        } else {
            carriedFrom
        }
        guard let source else {
            return
        }
        let lock: SQLQueryString = sql.dialect.name == "postgresql" ? "FOR UPDATE" : ""
        let current = try await sql.raw("""
            SELECT id FROM integration_credentials WHERE id = \(bind: source) AND revocation_audit_id IS NULL \(lock)
            """)
            .first()
        guard current != nil else { throw Failure.unavailable }
    }

    /// The adapter holds its reviewed target lock and supplies current platform authority.
    static func assignPlatformCredential(
        _ assignment: Assignment, target: Target, on transaction: any Database, refreshAuthority: RefreshPlatformAuthority
    ) async throws {
        let sql = try await lockPlatformCredential(assignment.credentialID, target: target, on: transaction)
        let existing = try await sql.raw("""
            SELECT id FROM integration_credential_assignments
            WHERE id = \(bind: assignment.id) AND credential_id = \(bind: assignment.credentialID)
                AND group_id = \(bind: assignment.groupID) AND revocation_audit_id IS NULL
            """)
            .first()
        let authorize = try await refreshAuthority()
        let actor = try authorize()
        if existing != nil {
            return
        }
        let event = try await AuditRepository.recordMutation(.init(
            context: actor,
            action: .integrationCredentialAssigned,
            scope: .platform,
            target: .init(id: assignment.id, version: assignment.auditBinding)
        ), on: transaction)
        try await sql.raw("""
            INSERT INTO integration_credential_assignments (id, credential_id, group_id, grant_audit_id)
            VALUES (\(bind: assignment.id), \(bind: assignment.credentialID), \(bind: assignment.groupID), \(bind: event.id))
            """)
            .run()
        _ = try authorize()
    }

    /// Revocation may be repeated for the same assignment without affecting its replacement.
    static func revokePlatformAssignment(
        _ assignment: Assignment, target: Target, on transaction: any Database, refreshAuthority: RefreshPlatformAuthority
    ) async throws {
        let sql = try await lockPlatformCredential(assignment.credentialID, target: target, on: transaction, includeRevoked: true)
        let scope: SQLQueryString = """
            id = \(bind: assignment.id) AND credential_id = \(bind: assignment.credentialID) AND group_id = \(bind: assignment.groupID)
            """
        let row = try await sql.raw("SELECT revocation_audit_id FROM integration_credential_assignments WHERE \(scope)").first()
        let authorize = try await refreshAuthority()
        let actor = try authorize()
        guard let row else { throw Failure.unavailable }
        if try row.decode(column: "revocation_audit_id", as: UUID?.self) != nil {
            return
        }
        let event = try await AuditRepository.recordMutation(.init(
            context: actor,
            action: .integrationCredentialAssignmentRevoked,
            scope: .platform,
            target: .init(id: assignment.id, version: assignment.auditBinding)
        ), on: transaction)
        let changed = try await sql.raw("""
            UPDATE integration_credential_assignments SET revocation_audit_id = \(bind: event.id)
            WHERE \(scope) AND revocation_audit_id IS NULL RETURNING id
            """)
            .first()
        guard changed != nil else { throw Failure.unavailable }
        _ = try authorize()
    }

    private static func lockPlatformCredentialIdentity(_ id: UUID, on sql: any SQLDatabase) async throws {
        if sql.dialect.name == "postgresql" {
            let identity = "trove-integration-credential:" + id.uuidString.lowercased()
            let acquired = try await sql.raw("""
                SELECT pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(\(bind: identity), 0))
                WHERE pg_catalog.current_setting('transaction_isolation') = 'read committed'
                """)
                .first()
            guard acquired != nil else { throw Failure.unavailable }
        } else {
            try await lockSQLiteCredentialWriter(on: sql)
        }
    }

    static func lockSQLiteCredentialWriter(on sql: any SQLDatabase) async throws {
        if sql.dialect.name == "sqlite" {
            // Claim the writer slot before a read can establish a deferred transaction snapshot.
            try await sql.raw("UPDATE integration_credentials SET label = label WHERE 1 = 0").run()
        }
    }

    static func lockPlatformCredential(
        _ id: UUID, target: Target, on transaction: any Database, includeRevoked: Bool = false
    ) async throws -> any SQLDatabase {
        guard transaction.inTransaction, let sql = transaction as? any SQLDatabase else { throw Failure.unavailable }
        try await lockSQLiteCredentialWriter(on: sql)
        let postgres = sql.dialect.name == "postgresql"
        let collation: SQLQueryString = postgres ? "COLLATE \"C\"" : "COLLATE BINARY"
        let lock: SQLQueryString = postgres
            ? "AND pg_catalog.current_setting('transaction_isolation') = 'read committed' FOR UPDATE"
            : ""
        let current: SQLQueryString = includeRevoked ? "" : "AND revocation_audit_id IS NULL"
        let row = try await sql.raw("""
            SELECT id FROM integration_credentials
            WHERE id = \(bind: id) AND owner_group_id IS NULL \(current)
                AND adapter \(collation) = \(bind: target.adapter) AND target \(collation) = \(bind: target.target)
                AND target_revision \(collation) = \(bind: target.revision) AND operation \(collation) = \(bind: target.operation)
                \(lock)
            """)
            .first()
        guard row != nil else { throw Failure.unavailable }
        return sql
    }
}
