// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit


extension InferenceConnectionService {
    enum CredentialSelection: Sendable {
        case teamOwned
        case assigned(assignmentID: UUID, versionID: UUID)

        fileprivate var assignment: (id: UUID, versionID: UUID)? {
            guard case let .assigned(id, versionID) = self else {
                return nil
            }
            return (id, versionID)
        }
    }

    struct CredentialSelectionRequest: Sendable {
        let groupID: UUID
        let connectionID: UUID
        let expectedSelectionID: UUID?
        let selection: CredentialSelection
    }

    private static func validateSelection(
        _ request: CredentialSelectionRequest, connection: Connection, route: Route, on transaction: any Database
    ) async throws {
        guard let assignment = request.selection.assignment else {
            guard route.teamCredentialStore != nil else { throw Failure.unavailable }
            return
        }
        guard route.platformCredentialVault != nil else { throw Failure.unavailable }
        let reviewed = ReviewedCredentialRoute(id: connection.routeID, generation: route.generation, evidenceSHA256: route.evidenceSHA256)
        do {
            _ = try await IntegrationCredentialRepository.resolve(
                .platformAssignment(assignment.id),
                groupID: request.groupID,
                target: reviewed.target(),
                on: transaction,
                expectedVersionID: assignment.versionID
            )
        } catch IntegrationCredentialRepository.Failure.unavailable {
            throw Failure.unavailable
        }
    }

    private static func recordCredentialSelection(
        _ request: CredentialSelectionRequest, connection: Connection, route: Route, actor: AuditEvent.Context, on transaction: any Database
    ) async throws -> UUID {
        guard let sql = transaction as? any SQLDatabase else { throw Failure.unavailable }
        let assignmentID = request.selection.assignment?.id
        let platformVersionID = request.selection.assignment?.versionID
        let pending = try await sql.raw("""
            SELECT id FROM inference_credential_versions
            WHERE connection_id = \(bind: request.connectionID) AND state IN ('dispatching', 'uncertain', 'confirmed')
            LIMIT 1
            """)
            .first()
        guard pending == nil else { throw Failure.unavailable }
        let teamVersion: UUID? = if assignmentID == nil {
            try await sql.raw("""
                SELECT id FROM inference_credential_versions WHERE connection_id = \(bind: request.connectionID) AND state = 'active'
                """)
                .first()?
                .decode(column: "id", as: UUID.self)
        } else {
            nil
        }
        let binding = selectionAuditBinding(
            prior: connection.selectionID,
            assignment: assignmentID,
            version: platformVersionID ?? teamVersion,
            routeID: connection.routeID,
            route: route
        )
        let receipt = try await AuditRepository.recordMutation(.init(
            context: actor,
            action: .inferenceCredentialSelectionChanged,
            scope: .group(groupID: request.groupID),
            target: .init(id: request.connectionID, version: binding)
        ), on: transaction)
        let updated = try await sql.raw("""
            UPDATE inference_connections SET platform_assignment_id = \(bind: assignmentID),
                platform_version_id = \(bind: platformVersionID), credential_selection_audit_id = \(bind: receipt.id)
            WHERE id = \(bind: request.connectionID) AND group_id = \(bind: request.groupID) AND disabled_at IS NULL
                AND credential_selection_audit_id IS NOT DISTINCT FROM \(bind: request.expectedSelectionID)
            RETURNING id
            """)
            .first()
        guard updated != nil else { throw Failure.unavailable }
        return receipt.id
    }

    /// SQL counterpart: CreateInferenceConnections.invalidCredentialSelection.
    private static func selectionAuditBinding(prior: UUID?, assignment: UUID?, version: UUID?, routeID: String, route: Route) -> String {
        func hex(_ value: String) -> String { value.utf8.map { String(format: "%02x", $0) }.joined() }
        return [
            prior?.uuidString.lowercased() ?? "initial", assignment?.uuidString.lowercased() ?? "team", version?.uuidString.lowercased() ?? "none",
            hex(routeID), String(route.generation), hex(route.revision), route.evidenceSHA256
        ].joined(separator: "/")
    }

    /// The returned audit ID is the epoch for the next selection. A shared rotation requires explicit reselection.
    func selectCredential(_ request: CredentialSelectionRequest) async throws -> UUID? {
        let access = try await authorization.prepareInferenceConnectionAccess(.manageCredentials, groupID: request.groupID)
        return try await database.transaction { transaction in
            try await TeamRows.useReadCommitted(on: transaction)
            guard let sql = transaction as? any SQLDatabase else { throw Failure.unavailable }
            _ = try await authorization.authorizeInferenceConnection(
                access, permission: .manageCredentials, groupID: request.groupID, on: transaction
            )
            let connection = try await Self.lockConnection(groupID: request.groupID, connectionID: request.connectionID, on: sql)
            let initialActor = try await authorizeCredentialMaintenance(
                access, groupID: request.groupID, routeID: connection.routeID, defaultGrant: connection.defaultGrant, on: transaction, refresh: false
            )
            guard connection.disabledAt == nil, initialActor.delegationID == nil,
                  let route = configuredRoute(connection.routeID, for: request.groupID) else { throw Failure.unavailable }
            guard connection.selectionID == request.expectedSelectionID else {
                let current = try await authorization.refreshInferenceConnectionAccess(access)
                _ = try await authorization.authorizeInferenceConnection(
                    current, permission: .manageCredentials, groupID: request.groupID, on: transaction
                )
                throw ServerError.conflict("Inference credential selection changed. Reload the connection.")
            }

            let assignment = request.selection.assignment
            try await Self.validateSelection(request, connection: connection, route: route, on: transaction)
            // Refresh the captured identity after taking the connection, route and any custody locks.
            let current = try await authorization.refreshInferenceConnectionAccess(access)
            let actor = try await authorization.authorizeInferenceConnection(
                current, permission: .manageCredentials, groupID: request.groupID, on: transaction
            )
            if assignment?.id == connection.platformAssignmentID, assignment?.versionID == connection.platformVersionID {
                return connection.selectionID
            }
            return try await Self.recordCredentialSelection(request, connection: connection, route: route, actor: actor, on: transaction)
        }
    }
}
