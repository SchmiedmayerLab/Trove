// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit


extension InferenceConnectionService {
    struct CredentialAssignmentChoice: Decodable, Sendable {
        enum CodingKeys: String, CodingKey {
            case id, label, selected
            case credentialID = "credential_id"
            case versionID = "version_id"
        }

        let id: UUID
        let credentialID: UUID
        let versionID: UUID
        let label: String
        let selected: Bool
    }

    struct CredentialSelectionState: Sendable {
        let supportsTeamOwnedCredential: Bool
        let epoch: UUID?
        let selectedAssignment: CredentialAssignmentChoice?
        let choices: [CredentialAssignmentChoice]
    }

    private struct CredentialChoicePageChanged: Error {}

    private static func credentialChoicePage(
        connection: Connection, groupID: UUID, target: IntegrationCredentialRepository.Target, page: CredentialPage, on sql: any SQLDatabase
    ) throws -> SQLQueryString {
        let cursor = try page.cursor(column: "granted.id")
        return """
            WITH granted AS (
                SELECT assignment.id, credential.id AS credential_id, credential.label
                FROM integration_credential_assignments AS assignment
                JOIN integration_credentials AS credential ON credential.id = assignment.credential_id
                WHERE assignment.group_id = \(bind: groupID) AND assignment.revocation_audit_id IS NULL
                    AND credential.owner_group_id IS NULL AND credential.revocation_audit_id IS NULL AND \(target.predicate(on: sql))
            ), choices AS (
                SELECT granted.id, granted.credential_id, version.id AS version_id, granted.label
                FROM granted JOIN integration_credential_versions AS version
                    ON version.credential_id = granted.credential_id AND version.state = 'active'
                WHERE TRUE \(cursor)
                ORDER BY granted.id LIMIT \(bind: page.limit)
            ), selection_page AS (
                SELECT id, credential_id, version_id, label, FALSE AS selected FROM choices
                UNION ALL
                SELECT granted.id, granted.credential_id, version.id AS version_id, granted.label, TRUE AS selected
                FROM granted JOIN integration_credential_versions AS version
                    ON version.credential_id = granted.credential_id AND version.id = \(bind: connection.platformVersionID)
                WHERE granted.id = \(bind: connection.platformAssignmentID)
            )
            """
    }

    private static func lockedCredentialChoices(
        _ selectionPage: SQLQueryString, on sql: any SQLDatabase
    ) async throws -> [CredentialAssignmentChoice] {
        let postgres = sql.dialect.name == "postgresql"
        let locked: Set<UUID>
        if postgres {
            // Custody writers take the parent row before changing versions or grants.
            let rows = try await sql.raw("""
                \(selectionPage)
                SELECT credential.id FROM integration_credentials AS credential
                WHERE credential.id IN (SELECT credential_id FROM selection_page)
                ORDER BY credential.id FOR SHARE OF credential
                """)
                .all()
            locked = try Set(rows.map { try $0.decode(column: "id", as: UUID.self) })
        } else {
            locked = []
        }
        let choices = try await sql.raw("\(selectionPage) SELECT * FROM selection_page ORDER BY id")
            .all(decoding: CredentialAssignmentChoice.self)
        // A writer may have committed before a lock was granted and shifted the page.
        // Retry the whole transaction to acquire any newly visible scopes in order.
        guard !postgres || choices.allSatisfy({ locked.contains($0.credentialID) }) else {
            throw CredentialChoicePageChanged()
        }
        return choices
    }

    func credentialSelectionState(groupID: UUID, connectionID: UUID, page: CredentialPage) async throws -> CredentialSelectionState {
        for _ in 0..<2 {
            do {
                return try await readCredentialSelectionState(groupID: groupID, connectionID: connectionID, page: page)
            } catch is CredentialChoicePageChanged {
                continue
            }
        }
        throw Failure.unavailable
    }

    private func readCredentialSelectionState(groupID: UUID, connectionID: UUID, page: CredentialPage) async throws -> CredentialSelectionState {
        let access = try await authorization.prepareInferenceConnectionAccess(.manageCredentials, groupID: groupID)
        return try await database.transaction { transaction in
            try await TeamRows.useReadCommitted(on: transaction)
            guard let sql = transaction as? any SQLDatabase else { throw Failure.unavailable }
            try await IntegrationCredentialRepository.lockSQLiteCredentialWriter(on: sql)
            _ = try await authorization.authorizeInferenceConnection(access, permission: .manageCredentials, groupID: groupID, on: transaction)
            let lock: SQLQueryString = sql.dialect.name == "postgresql" ? "FOR SHARE" : ""
            let row = try await sql.raw("""
                SELECT route_id, disabled_at, default_revision, default_grant_sequence,
                    platform_assignment_id, platform_version_id, credential_selection_audit_id
                FROM inference_connections
                WHERE id = \(bind: connectionID) AND group_id = \(bind: groupID) AND disabled_at IS NULL \(lock)
                """)
                .first(decoding: Connection.self)
            guard let connection = row, let route = configuredRoute(connection.routeID, for: groupID) else { throw Failure.unavailable }
            _ = try await authorizeCredentialMaintenance(
                access, groupID: groupID, routeID: connection.routeID, defaultGrant: connection.defaultGrant, on: transaction, refresh: false
            )
            let assignments: [CredentialAssignmentChoice]
            if route.platformCredentialVault != nil {
                let reviewed = ReviewedCredentialRoute(id: connection.routeID, generation: route.generation, evidenceSHA256: route.evidenceSHA256)
                let selectionPage = try Self.credentialChoicePage(
                    connection: connection, groupID: groupID, target: reviewed.target(), page: page, on: sql
                )
                assignments = try await Self.lockedCredentialChoices(selectionPage, on: sql)
            } else {
                assignments = []
            }
            let current = try await authorization.refreshInferenceConnectionAccess(access)
            _ = try await authorization.authorizeInferenceConnection(current, permission: .manageCredentials, groupID: groupID, on: transaction)
            return .init(
                supportsTeamOwnedCredential: route.teamCredentialStore != nil,
                epoch: connection.selectionID,
                selectedAssignment: assignments.first(where: \.selected),
                choices: assignments.filter { !$0.selected }
            )
        }
    }
}
