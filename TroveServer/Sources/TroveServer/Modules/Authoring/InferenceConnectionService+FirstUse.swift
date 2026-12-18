// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Crypto
import Fluent
import Foundation
import SQLKit


extension InferenceConnectionService {
    struct FirstUseRequest: Sendable {
        let groupID: UUID
        let connectionID: UUID
        let route: ReviewedCredentialRoute
        let label: String
        let defaultGrant: DefaultGrant?

        func creationBinding(revision: String, actor: AuditActor) -> String {
            // Length prefixes preserve exact UTF-8 field boundaries across retries.
            let fields = [
                actor.issuer, actor.subject, route.id, String(route.generation), revision, route.evidenceSHA256, label,
                defaultGrant?.revision.uuidString ?? "", defaultGrant.map { String($0.sequence) } ?? ""
            ]
            let bytes = Data(fields.flatMap { Array("\($0.utf8.count):\($0)".utf8) })
            let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            return "first-use:\(digest)"
        }
    }

    private static func hasFirstUseReceipt(id: UUID, groupID: UUID, creationBinding: String, on sql: any SQLDatabase) async throws -> Bool {
        // The audit receipt and the immutable connection identity are committed together.
        let receipt = try await sql.raw("""
            SELECT 1 FROM audit_events
            WHERE study_id IS NULL AND group_id = \(bind: groupID) AND target_id = \(bind: id)
                AND action = \(bind: AuditEvent.Action.inferenceConnectionCreated.rawValue) AND target_version = \(bind: creationBinding)
            LIMIT 1
            """)
            .first()
        return receipt != nil
    }

    /// The caller has validated the registration and team grant under the route and settings locks.
    func insertConnectionWithLockedRoute(
        _ registration: ConnectionRegistration,
        actor: AuditEvent.Context,
        on transaction: any Database,
        id: UUID,
        creationBinding: String?
    ) async throws -> UUID {
        guard transaction.inTransaction, let sql = transaction as? any SQLDatabase else { throw Failure.unavailable }
        let (groupID, routeID, label, defaultGrant) = (registration.groupID, registration.routeID, registration.label, registration.defaultGrant)
        // The SQLite history trigger rejects even an ignored insert of an existing ID.
        // The conflict clause also covers simultaneous inserts on PostgreSQL.
        let inserted = try await sql.raw("""
            INSERT INTO inference_connections (id, group_id, label, route_id, default_revision, default_grant_sequence)
            SELECT \(bind: id), \(bind: groupID), \(bind: label), \(bind: routeID), \(bind: defaultGrant?.revision), \(bind: defaultGrant?.sequence)
            WHERE NOT EXISTS (SELECT 1 FROM inference_connections WHERE id = \(bind: id))
            ON CONFLICT (id) DO NOTHING RETURNING id
            """)
            .first()
        if inserted == nil {
            guard let creationBinding else { throw Failure.unavailable }
            guard try await Self.hasFirstUseReceipt(
                id: id, groupID: groupID, creationBinding: creationBinding, on: sql
            ) else { throw Failure.connectionIDConflict }
            return id
        }
        try await AuditRepository.recordMutation(.init(
            context: actor, action: .inferenceConnectionCreated, scope: .group(groupID: groupID), target: .init(id: id, version: creationBinding)
        ), on: transaction)
        return id
    }

    func create(_ request: FirstUseRequest) async throws -> Metadata {
        let label = try Self.normalizedLabel(request.label)
        let groupID = request.groupID
        let routeID = request.route.id
        let access = try await authorizedGroupAccess(.manageCredentials, groupID: groupID)
        return try await database.transaction { transaction in
            try await TeamRows.useReadCommitted(on: transaction)
            guard let sql = transaction as? any SQLDatabase else { throw Failure.unavailable }
            try await IntegrationCredentialRepository.lockSQLiteCredentialWriter(on: sql)
            try await InferenceRouteRegistration.lock(routeID, on: transaction)
            let settings = try await InferencePlatformDefault.readIfPresent(on: sql, lockForEligibility: true)
            // The locks may have waited while the token or the team membership changed.
            let actor = try await authorizeCurrentFirstUse(access, groupID: groupID, on: transaction)
            let route = try await validateFirstUseRoute(request, settings: settings, on: sql)
            let registration = ConnectionRegistration(groupID: groupID, routeID: routeID, label: label, defaultGrant: request.defaultGrant)
            let binding = request.creationBinding(revision: route.revision, actor: actor.actor)
            let id: UUID?
            do {
                id = try await insertConnectionWithLockedRoute(
                    registration, actor: actor, on: transaction, id: request.connectionID, creationBinding: binding
                )
            } catch Failure.connectionIDConflict {
                id = nil
            }
            _ = try await authorizeCurrentFirstUse(access, groupID: groupID, on: transaction)
            guard let id else { throw ServerError.conflict("This connection ID is already in use") }

            // Return the original inactive receipt even if the connection has since been configured.
            return Metadata(
                id: id,
                routeID: routeID,
                label: label,
                status: .awaitingCredential,
                credentialRevision: nil,
                lastFour: nil,
                disabledAt: nil,
                routeGeneration: route.generation,
                routeRevision: route.revision,
                evidenceSHA256: route.evidenceSHA256,
                approval: nil
            )
        }
    }

    private func validateFirstUseRoute(
        _ request: FirstUseRequest, settings: InferencePlatformDefault?, on sql: any SQLDatabase
    ) async throws -> Route {
        let routeID = request.route.id
        guard let route = configuredRoute(routeID, for: request.groupID) else { throw Failure.unavailable }
        guard try await InferenceRouteRegistration.matches(routeID, route, on: sql) else { throw Failure.policyChanged }
        guard let settings else { throw Failure.unavailable }
        try await settings.requireTeamRoute(routeID, route: route, groupID: request.groupID, defaultGrant: request.defaultGrant, on: sql)
        guard route.generation == request.route.generation,
              route.evidenceSHA256.utf8.elementsEqual(request.route.evidenceSHA256.utf8) else { throw Failure.policyChanged }
        return route
    }

    private func authorizeCurrentFirstUse(
        _ access: InferenceConnectionAccess, groupID: UUID, on transaction: any Database
    ) async throws -> AuditEvent.Context {
        let current = try await authorization.refreshInferenceConnectionAccess(access)
        return try await authorization.authorizeInferenceConnection(current, permission: .manageCredentials, groupID: groupID, on: transaction)
    }
}
