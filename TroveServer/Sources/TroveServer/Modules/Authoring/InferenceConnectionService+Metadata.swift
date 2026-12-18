// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit


extension InferenceConnectionService {
    struct Metadata: Codable, Sendable {
        enum Status: String, Codable, Sendable {
            case disabled
            case unavailable
            case awaitingCredential
            case awaitingApproval
            case ready
        }

        let id: UUID
        let routeID: String
        let label: String
        let status: Status
        let credentialRevision: UUID?
        let lastFour: String?
        let disabledAt: Date?
        let routeGeneration: Int64?
        let routeRevision: String?
        let evidenceSHA256: String?
        let approval: PolicyApproval?
    }

    private struct MetadataRow: Decodable {
        enum CodingKeys: String, CodingKey {
            case label
            case routeID = "route_id"
            case credentialRevision = "credential_revision"
            case lastFour = "last_four"
            case platformAssignmentID = "platform_assignment_id"
            case platformVersionID = "platform_version_id"
            case disabledAt = "disabled_at"
            case defaultRevision = "default_revision"
            case defaultSequence = "default_grant_sequence"
            case registeredGeneration = "registered_generation"
            case registeredRevision = "registered_revision"
            case registeredEvidenceSHA256 = "registered_evidence_sha256"
            case approvalID = "approval_id"
            case approvalRouteGeneration = "approval_route_generation"
            case approvalRouteRevision = "approval_route_revision"
            case approvalEvidenceSHA256 = "approval_evidence_sha256"
            case approvalValidFrom = "approval_valid_from"
            case approvalValidUntil = "approval_valid_until"
        }

        let routeID: String
        let label: String
        let credentialRevision: UUID?
        let lastFour: String?
        let platformAssignmentID: UUID?
        let platformVersionID: UUID?
        let disabledAt: Date?
        let defaultRevision: UUID?
        let defaultSequence: Int64?
        let registeredGeneration: Int64?
        let registeredRevision: String?
        let registeredEvidenceSHA256: String?
        let approvalID: UUID?
        let approvalRouteGeneration: Int64?
        let approvalRouteRevision: String?
        let approvalEvidenceSHA256: String?
        let approvalValidFrom: Date?
        let approvalValidUntil: Date?

        var defaultGrant: DefaultGrant? {
            guard let defaultRevision, let defaultSequence else {
                return nil
            }
            return .init(revision: defaultRevision, sequence: defaultSequence)
        }

        var approval: PolicyApproval? {
            guard let approvalID, let approvalRouteGeneration, let approvalRouteRevision,
                  let approvalEvidenceSHA256, let approvalValidFrom, let approvalValidUntil else {
                return nil
            }
            return .init(
                id: approvalID,
                routeGeneration: approvalRouteGeneration,
                routeRevision: approvalRouteRevision,
                evidenceSHA256: approvalEvidenceSHA256,
                validFrom: approvalValidFrom,
                validUntil: approvalValidUntil
            )
        }
    }

    private static func status(for row: MetadataRow, route: Route?, credentialRevision: UUID?, approval: PolicyApproval?) -> Metadata.Status {
        guard row.disabledAt == nil else {
            return .disabled
        }
        guard let route else {
            return .unavailable
        }
        guard credentialRevision != nil else {
            return row.platformAssignmentID == nil ? .awaitingCredential : .unavailable
        }

        guard let approval,
              route.generation == approval.routeGeneration,
              route.revision.utf8.elementsEqual(approval.routeRevision.utf8),
              route.evidenceSHA256.utf8.elementsEqual(approval.evidenceSHA256.utf8) else {
            return .awaitingApproval
        }
        return .ready
    }

    private static func metadataRevision(
        _ row: MetadataRow, groupID: UUID, route: Route?, on transaction: any Database
    ) async throws -> UUID? {
        guard let assignment = row.platformAssignmentID else {
            return row.credentialRevision
        }
        guard row.disabledAt == nil, let route, route.platformCredentialVault != nil, let version = row.platformVersionID else {
            return nil
        }
        let reviewed = ReviewedCredentialRoute(id: row.routeID, generation: route.generation, evidenceSHA256: route.evidenceSHA256)
        do {
            return try await IntegrationCredentialRepository.resolve(
                .platformAssignment(assignment), groupID: groupID, target: reviewed.target(), on: transaction, expectedVersionID: version
            ).versionID
        } catch IntegrationCredentialRepository.Failure.unavailable {
            return nil
        }
    }

    private static func eligible(_ row: MetadataRow, route: Route?, groupID: UUID, on sql: any SQLDatabase) async throws -> Bool {
        guard let route else {
            return false
        }
        do {
            try await Self.requireTeamRoute(
                row.routeID, route: route, groupID: groupID, defaultGrant: row.defaultGrant, on: sql, lockSettings: false
            )
            return true
        } catch Failure.unavailable {
            return false
        }
    }

    /// The caller has authorized the group in this transaction.
    func metadata(groupID: UUID, connectionID: UUID, on transaction: any Database) async throws -> Metadata {
        guard transaction.inTransaction, let sql = transaction as? any SQLDatabase else { throw Failure.unavailable }
        let now = Date()
        let rows = try await sql.raw("""
            SELECT connection.label, connection.route_id, connection.disabled_at, connection.default_revision, connection.default_grant_sequence,
                connection.platform_assignment_id, connection.platform_version_id, credential.id AS credential_revision, credential.last_four,
                CAST(registration.generation AS BIGINT) AS registered_generation,
                registration.route_revision AS registered_revision, registration.evidence_sha256 AS registered_evidence_sha256,
                CAST(approval.route_generation AS BIGINT) AS approval_route_generation,
                approval.id AS approval_id, approval.route_revision AS approval_route_revision,
                approval.evidence_sha256 AS approval_evidence_sha256, approval.valid_from AS approval_valid_from,
                approval.valid_until AS approval_valid_until
            FROM inference_connections AS connection
            LEFT JOIN inference_credential_versions AS credential
                ON credential.connection_id = connection.id AND credential.state = 'active' AND connection.platform_assignment_id IS NULL
            LEFT JOIN inference_route_registrations AS registration
                ON registration.route_id = connection.route_id AND NOT registration.retired
            LEFT JOIN inference_connection_approvals AS approval
                ON approval.connection_id = connection.id AND approval.purpose = 'questionnaire-authoring'
                    AND approval.route_generation = registration.generation
                    AND approval.valid_from <= \(bind: now) AND approval.valid_until > \(bind: now) AND approval.revoked_at IS NULL
            WHERE connection.id = \(bind: connectionID) AND connection.group_id = \(bind: groupID)
            LIMIT 2
            """)
            .all(decoding: MetadataRow.self)
        guard let row = rows.first else { throw Failure.unavailable }
        let approval = rows.count == 1 ? row.approval : nil
        let route = configuredRoute(row.routeID, for: groupID).flatMap { configured -> Route? in
            guard configured.generation == row.registeredGeneration,
                  let revision = row.registeredRevision, configured.revision.utf8.elementsEqual(revision.utf8),
                  let digest = row.registeredEvidenceSHA256, configured.evidenceSHA256.utf8.elementsEqual(digest.utf8) else {
                return nil
            }
            return configured
        }
        let eligible = try await Self.eligible(row, route: route, groupID: groupID, on: sql)
        let availableRoute = eligible ? route : nil
        let revision = try await Self.metadataRevision(row, groupID: groupID, route: availableRoute, on: transaction)
        return Metadata(
            id: connectionID,
            routeID: row.routeID,
            label: row.label,
            status: Self.status(for: row, route: availableRoute, credentialRevision: revision, approval: approval),
            credentialRevision: revision,
            lastFour: row.lastFour,
            disabledAt: row.disabledAt,
            routeGeneration: route?.generation,
            routeRevision: route?.revision,
            evidenceSHA256: route?.evidenceSHA256,
            approval: approval
        )
    }

    /// The response carries only group-visible metadata. Credential locators stay in the admission path.
    func metadata(groupID: UUID, connectionID: UUID) async throws -> Metadata {
        let access = try await authorization.prepareInferenceConnectionAccess(.readMetadata, groupID: groupID)
        return try await database.transaction { transaction in
            try await TeamRows.useReadCommitted(on: transaction)
            _ = try await authorization.authorizeInferenceConnection(access, permission: .readMetadata, groupID: groupID, on: transaction)
            return try await metadata(groupID: groupID, connectionID: connectionID, on: transaction)
        }
    }
}
