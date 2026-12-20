//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Fluent
import Foundation
import SQLKit


/// All access uses the caller's study-locked transaction; no independent authority store.
enum DelegationRepository {
    struct Times: Sendable {
        let created: Int64
        let expires: Int64
        let revoked: Int64?
    }

    static func find(id: UUID, studyID: UUID, on transaction: any Database) async throws -> DelegationGrant? {
        let sql = try requireTransaction(transaction)
        return try await sql.raw("SELECT * FROM study_delegations WHERE id = \(bind: id) AND study_id = \(bind: studyID)")
            .first()
            .map { try DelegationGrant(row: $0) }
    }

    static func list(
        studyID: UUID, owner: AuditActor?, before: UUID?, limit: Int, on transaction: any Database
    ) async throws -> DelegationPage {
        guard (1...100).contains(limit) else { throw ServerError.badRequest("Delegation page limit must be between 1 and 100") }
        let sql = try requireTransaction(transaction)
        var scope: SQLQueryString = "study_id = \(bind: studyID)"
        if let owner {
            scope = "\(scope) AND grantor_issuer = \(bind: owner.issuer) AND grantor_subject = \(bind: owner.subject)"
        }
        var boundary: SQLQueryString = ""
        if let before {
            let anchor = try await sql.raw("SELECT id FROM study_delegations WHERE \(scope) AND id = \(bind: before)").first()
            guard anchor != nil else {
                throw ServerError.badRequest("Invalid delegation page cursor")
            }
            boundary = """
                AND (created_at, id) < (SELECT created_at, id FROM study_delegations WHERE \(scope) AND id = \(bind: before))
                """
        }
        let rows = try await sql.raw("""
            SELECT * FROM study_delegations WHERE \(scope) \(boundary) ORDER BY created_at DESC, id DESC LIMIT \(bind: limit + 1)
            """)
            .all()
        let grants = try rows.prefix(limit).map { try DelegationGrant(row: $0) }
        return .init(grants: grants, nextBefore: rows.count > limit ? grants.last?.id : nil)
    }

    static func create(_ grant: DelegationGrant, on transaction: any Database) async throws {
        let sql = try requireTransaction(transaction)
        guard let membership = try await TeamAuthority.membership(of: grant.grantor, in: grant.groupID, on: transaction),
              membership.id == grant.grantorMembershipID, grant.createdAt >= membership.since,
              try await !hasRevocation(id: grant.id, on: transaction) else { throw ServerError.forbidden }
        try await sql.raw("""
            INSERT INTO study_delegations
                (id, study_id, group_id, grantor_membership_id, grantor_issuer, grantor_subject, client_id, preset, created_at, expires_at)
            VALUES (\(bind: grant.id), \(bind: grant.studyID), \(bind: grant.groupID), \(bind: grant.grantorMembershipID),
                \(bind: RedactedSQLBind(value: grant.grantor.issuer)), \(bind: RedactedSQLBind(value: grant.grantor.subject)),
                \(bind: grant.clientID), \(bind: grant.preset.rawValue), \(bind: grant.createdAt), \(bind: grant.expiresAt))
            """)
            .run()
    }

    /// Revocation audit survives the loss of its native grant row, and prevents any later reuse of that UUID.
    static func hasRevocation(id: UUID, on transaction: any Database) async throws -> Bool {
        let sql = try requireTransaction(transaction)
        return try await !sql.raw("""
            SELECT id FROM audit_events WHERE action = 'delegation.revoked'
                AND lower(CAST(target_id AS TEXT)) = \(bind: id.uuidString.lowercased()) LIMIT 1
            """)
            .all().isEmpty
    }

    private static func micros(_ column: String, on sql: any SQLDatabase) -> SQLQueryString {
        if sql.dialect.name == "sqlite" {
            return "CAST(round(\(ident: column) * 1000000) AS BIGINT)"
        }
        return "(extract(epoch FROM \(ident: column)) * 1000000)::bigint"
    }

    static func times(_ id: UUID, on transaction: any Database) async throws -> Times {
        let sql = try requireTransaction(transaction)
        guard let row = try await sql.raw("""
            SELECT \(micros("created_at", on: sql)) AS created, \(micros("expires_at", on: sql)) AS expires,
                \(micros("revoked_at", on: sql)) AS revoked FROM study_delegations WHERE id = \(bind: id)
            """)
            .first() else { throw RecoveryGateError.missingTarget }
        return try .init(
            created: row.decode(column: "created", as: Int64.self),
            expires: row.decode(column: "expires", as: Int64.self),
            revoked: row.decode(column: "revoked", as: Int64?.self)
        )
    }

    static func revocationVersion(membership: UUID, created: Int64, expires: Int64, revoked: Int64) -> String {
        "\(membership.uuidString.lowercased()):\(created):\(expires):\(revoked)"
    }

    static func revocationVersion(_ grant: DelegationGrant, on transaction: any Database) async throws -> String {
        let times = try await times(grant.id, on: transaction)
        guard let revoked = times.revoked else { throw RecoveryGateError.mismatch }
        return revocationVersion(membership: grant.grantorMembershipID, created: times.created, expires: times.expires, revoked: revoked)
    }

    static func verifyRevocation(_ grant: DelegationGrant, on transaction: any Database, auditID: UUID? = nil) async throws {
        let sql = try requireTransaction(transaction)
        let version = try await revocationVersion(grant, on: transaction)
        let original: SQLQueryString = auditID.map { "AND id = \(bind: $0)" } ?? ""
        guard try await sql.raw("""
            SELECT id FROM audit_events WHERE action = 'delegation.revoked'
                AND lower(CAST(target_id AS TEXT)) = \(bind: grant.id.uuidString.lowercased())
                AND study_id = \(bind: grant.studyID) AND group_id = \(bind: grant.groupID)
                AND target_version = \(bind: version) AND outcome = 'succeeded' \(original)
            """)
            .all().count == 1 else { throw RecoveryGateError.mismatch }
    }

    static func revoke(_ grant: DelegationGrant, at date: Date, on transaction: any Database) async throws -> DelegationGrant {
        let sql = try requireTransaction(transaction)
        try await sql.raw("""
            UPDATE study_delegations SET revoked_at = \(bind: date)
            WHERE id = \(bind: grant.id) AND study_id = \(bind: grant.studyID) AND revoked_at IS NULL
            """)
            .run()
        guard let result = try await find(id: grant.id, studyID: grant.studyID, on: transaction) else {
            throw ServerError.forbidden
        }
        return result
    }

    private static func requireTransaction(_ database: any Database) throws -> any SQLDatabase {
        guard database.inTransaction else { throw AuditError.transactionRequired }
        guard let sql = database as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
        return sql
    }
}
