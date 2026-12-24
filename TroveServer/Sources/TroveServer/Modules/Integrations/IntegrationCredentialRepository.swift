// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit


enum IntegrationCredentialRepository {
    /// Each adapter maps its reviewed destination and permitted operation to these immutable values.
    struct Target: Sendable {
        let adapter: String
        let target: String
        let revision: String
        let operation: String

        func predicate(on sql: any SQLDatabase) -> SQLQueryString {
            let postgres = sql.dialect.name == "postgresql"
            let collation: SQLQueryString = postgres ? "COLLATE \"C\"" : "COLLATE BINARY"
            return """
                credential.adapter \(collation) = \(bind: adapter) AND credential.target \(collation) = \(bind: target)
                    AND credential.target_revision \(collation) = \(bind: revision)
                    AND credential.operation \(collation) = \(bind: operation)
                """
        }

        fileprivate func matches(_ row: Row) -> Bool {
            adapter.utf8.elementsEqual(row.adapter.utf8)
                && target.utf8.elementsEqual(row.target.utf8)
                && revision.utf8.elementsEqual(row.targetRevision.utf8)
                && operation.utf8.elementsEqual(row.operation.utf8)
        }
    }

    enum Selection: Sendable {
        case teamCredential(UUID)
        case platformAssignment(UUID)
    }

    struct Version: Sendable {
        let credentialID: UUID
        let versionID: UUID
        let reference: ManagedCredentialVault.Reference
    }

    enum Failure: Error, Equatable {
        case unavailable
    }

    fileprivate struct Row: Decodable {
        enum CodingKeys: String, CodingKey {
            case credentialID = "credential_id"
            case versionID = "version_id"
            case resource = "secret_resource"
            case version = "secret_version"
            case secretARN = "secret_arn"
            case adapter, target, operation
            case targetRevision = "target_revision"
        }

        let credentialID: UUID
        let versionID: UUID
        let resource: String
        let version: String
        let secretARN: String?
        let adapter: String
        let target: String
        let targetRevision: String
        let operation: String
    }

    /// The adapter authorizes the operation and locks its reviewed target before resolving a credential.
    /// Writers lock the credential row before changing its active version or one of its assignments.
    static func resolve(
        _ selection: Selection, groupID: UUID, target: Target, on transaction: any Database, expectedVersionID: UUID? = nil
    ) async throws -> Version {
        guard transaction.inTransaction, let sql = transaction as? any SQLDatabase else { throw Failure.unavailable }
        let assignmentJoin: SQLQueryString
        let scope: SQLQueryString
        switch selection {
        case .teamCredential(let id):
            assignmentJoin = ""
            scope = "credential.id = \(bind: id) AND credential.owner_group_id = \(bind: groupID)"
        case .platformAssignment(let id):
            assignmentJoin = "JOIN integration_credential_assignments AS assignment ON assignment.credential_id = credential.id"
            scope = """
                assignment.id = \(bind: id) AND assignment.group_id = \(bind: groupID)
                    AND assignment.revocation_audit_id IS NULL AND credential.owner_group_id IS NULL
                """
        }
        let postgres = sql.dialect.name == "postgresql"
        let reviewedTarget = target.predicate(on: sql)
        let lock: SQLQueryString = postgres
            ? "AND pg_catalog.current_setting('transaction_isolation') = 'read committed' FOR SHARE OF credential"
            : ""
        let selected = try await sql.raw("""
            SELECT credential.id FROM integration_credentials AS credential
            \(assignmentJoin)
            WHERE credential.revocation_audit_id IS NULL AND \(scope) AND \(reviewedTarget) \(lock)
            """)
            .first()
        guard selected != nil else { throw Failure.unavailable }
        let fence: SQLQueryString = if let expectedVersionID { "AND version.id = \(bind: expectedVersionID)" } else { "" }
        let row = try await sql.raw("""
            SELECT credential.id AS credential_id, version.id AS version_id, version.secret_resource,
                version.secret_version, version.secret_arn,
                credential.adapter, credential.target, credential.target_revision, credential.operation
            FROM integration_credentials AS credential
            \(assignmentJoin)
            JOIN integration_credential_versions AS version ON version.credential_id = credential.id AND version.state = 'active'
            WHERE credential.revocation_audit_id IS NULL AND \(scope) AND \(reviewedTarget) \(fence)
            """)
            .first(decoding: Row.self)
        guard let row, ManagedCredentialVault.Reference.isValidVersion(row.version), target.matches(row) else { throw Failure.unavailable }
        return .init(
            credentialID: row.credentialID,
            versionID: row.versionID,
            reference: .init(resource: row.resource, version: row.version, secretARN: row.secretARN)
        )
    }
}
