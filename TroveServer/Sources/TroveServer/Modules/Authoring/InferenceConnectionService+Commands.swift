// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit


extension InferenceConnectionService {
    enum CredentialTarget: Sendable {
        case create(routeID: String, label: String, defaultGrant: DefaultGrant? = nil)
        case rotate(connectionID: UUID)
    }

    private struct CredentialRequest: Sendable {
        let groupID: UUID
        let target: CredentialTarget
        let credential: Data
        let requestID: UUID
    }

    private enum CredentialPlan: Sendable {
        case replay(Metadata)
        case write(CredentialWrite)
    }

    private struct CredentialWrite: Sendable {
        let command: InferenceCredentialCommandStore.Command
        let routeID: String
        let route: Route
        let defaultGrant: DefaultGrant?
    }

    private struct CommandTarget {
        let id: UUID
        let operation: InferenceCredentialCommandStore.Operation
        let routeID: String
        let label: String?
        let defaultGrant: DefaultGrant?
        let disabledAt: Date?
        let platformAssignmentID: UUID?
        let selectionID: UUID?
    }

    private static func loadTarget(
        _ target: CredentialTarget, groupID: UUID, readOnly: Bool, on sql: any SQLDatabase
    ) async throws -> CommandTarget? {
        let lock: SQLQueryString
        if sql.dialect.name == "postgresql" {
            // Serialize writers on their target while allowing unrelated foreign-key checks.
            lock = readOnly ? " FOR SHARE" : " FOR NO KEY UPDATE"
        } else {
            lock = ""
            if !readOnly {
                try await IntegrationCredentialRepository.lockSQLiteCredentialWriter(on: sql)
            }
        }
        switch target {
        case let .create(routeID, label, defaultGrant):
            let row = try await sql.raw("SELECT id FROM groups WHERE id = \(bind: groupID)" + lock).first()
            return row.map { _ in
                CommandTarget(
                    id: groupID,
                    operation: .create,
                    routeID: routeID,
                    label: label,
                    defaultGrant: defaultGrant,
                    disabledAt: nil,
                    platformAssignmentID: nil,
                    selectionID: nil
                )
            }
        case .rotate(let connectionID):
            let existing = try await sql.raw("""
                SELECT route_id, disabled_at, default_revision, default_grant_sequence,
                    platform_assignment_id, platform_version_id, credential_selection_audit_id
                FROM inference_connections WHERE id = \(bind: connectionID) AND group_id = \(bind: groupID)\(lock)
                """)
                .first(decoding: Connection.self)
            return existing.map {
                CommandTarget(
                    id: connectionID,
                    operation: .rotate,
                    routeID: $0.routeID,
                    label: nil,
                    defaultGrant: $0.defaultGrant,
                    disabledAt: $0.disabledAt,
                    platformAssignmentID: $0.platformAssignmentID,
                    selectionID: $0.selectionID
                )
            }
        }
    }

    private func planCredentialCommand(
        _ request: CredentialRequest, commands: InferenceCredentialCommandStore
    ) async throws -> CredentialPlan {
        let access = try await authorizedGroupAccess(.manageCredentials, groupID: request.groupID)
        let replay = try await database.transaction { transaction in
            try await TeamRows.useReadCommitted(on: transaction)
            return try await inspectCredentialCommand(request, commands: commands, access: access, readOnly: true, on: transaction)
        }
        if let replay {
            return replay
        }
        // End the read transaction before taking the writer lock, then recheck for a concurrent commit.
        let result = try await database.transaction { transaction in
            try await TeamRows.useReadCommitted(on: transaction)
            return try await inspectCredentialCommand(request, commands: commands, access: access, readOnly: false, on: transaction)
        }
        guard let result else { throw Failure.unavailable }
        return result
    }

    private func inspectCredentialCommand(
        _ request: CredentialRequest,
        commands: InferenceCredentialCommandStore,
        access: InferenceConnectionAccess,
        readOnly: Bool,
        on transaction: any Database
    ) async throws -> CredentialPlan? {
        let groupID = request.groupID
        guard let sql = transaction as? any SQLDatabase else { throw Failure.unavailable }
        let loadedTarget = try await Self.loadTarget(request.target, groupID: groupID, readOnly: readOnly, on: sql)
        let currentAccess = try await authorization.refreshInferenceConnectionAccess(access)
        let actor = try await authorization.authorizeInferenceConnection(
            currentAccess, permission: .manageCredentials, groupID: groupID, on: transaction
        )
        guard let target = loadedTarget else { throw Failure.unavailable }
        let scope = InferenceCredentialCommandStore.Scope(
            groupID: groupID, targetID: target.id, operation: target.operation, actor: actor.actor, requestID: request.requestID
        )
        let binding = try scope.binding(routeID: target.routeID, label: target.label, defaultGrant: target.defaultGrant)
        let currentRoute = configuredRoute(target.routeID, for: groupID)
        // A pending command on a nonwritable route can still report a binding mismatch without taking writer locks.
        let pending: InferenceCredentialCommandStore.PendingLookup = readOnly && currentRoute?.teamCredentialStore != nil
            ? .skip : .verify(route: currentRoute)
        let existing = try await commands.find(
            scope: scope, credential: request.credential, binding: binding, on: transaction, pending: pending
        )
        if let receipt = existing?.receipt {
            try await authorizeCredentialReplay(receipt, target: target, groupID: groupID, access: access, on: transaction)
            return .replay(receipt)
        }
        guard let route = currentRoute, route.teamCredentialStore != nil else { throw Failure.unavailable }
        guard !readOnly else {
            return nil
        }
        guard target.disabledAt == nil, target.platformAssignmentID == nil else { throw Failure.unavailable }
        let currentActor = try await authorizeCredentialMaintenance(
            currentAccess, groupID: groupID, routeID: target.routeID, defaultGrant: target.defaultGrant, on: transaction
        )
        let command: InferenceCredentialCommandStore.Command
        if let existing {
            guard existing.selectionID == target.selectionID else { throw Failure.unavailable }
            command = existing
        } else {
            let connectionID = try await credentialCommandConnection(target, groupID: groupID, actor: currentActor, on: transaction)
            command = try await commands.insert(
                scope: scope, target: (connectionID, target.selectionID), payload: (request.credential, binding), route: route, on: transaction
            )
        }
        return .write(CredentialWrite(command: command, routeID: target.routeID, route: route, defaultGrant: target.defaultGrant))
    }

    private func authorizeCredentialReplay(
        _ receipt: Metadata, target: CommandTarget, groupID: UUID, access: InferenceConnectionAccess, on transaction: any Database
    ) async throws {
        if let grant = target.defaultGrant {
            // Check the grant against the persisted registration, including when the process has no route.
            guard let generation = receipt.routeGeneration, let sql = transaction as? any SQLDatabase else {
                throw Failure.unavailable
            }
            try await InferenceRouteRegistration.lock(target.routeID, on: transaction)
            guard try await InferenceRouteRegistration.isActive(target.routeID, generation: generation, on: sql) else {
                throw Failure.unavailable
            }
            let settings = try await InferencePlatformDefault.read(on: sql, lockForEligibility: true)
            try await settings.requireGrant(grant, routeID: target.routeID, generation: generation, groupID: groupID, on: sql)
        }
        let current = try await authorization.refreshInferenceConnectionAccess(access)
        _ = try await authorization.authorizeInferenceConnection(current, permission: .manageCredentials, groupID: groupID, on: transaction)
    }

    private func credentialCommandConnection(
        _ target: CommandTarget, groupID: UUID, actor: AuditEvent.Context, on transaction: any Database
    ) async throws -> UUID {
        guard let label = target.label else {
            return target.id
        }
        let registration = ConnectionRegistration(groupID: groupID, routeID: target.routeID, label: label, defaultGrant: target.defaultGrant)
        return try await insertConnection(registration, actor: actor, on: transaction)
    }

    /// Create and rotate share one replay path. The same command can never claim a second remote send.
    func writeCredential(
        groupID: UUID, target: CredentialTarget, credential: Data, requestID: UUID, authentication: CredentialEncryption
    ) async throws -> Metadata {
        guard !database.inTransaction else { throw Failure.unavailable }
        guard ManagedInferenceCredentialStore.isValidCredential(credential) else { throw ManagedInferenceCredentialStore.Failure.invalidCredential }
        let normalized: CredentialTarget
        switch target {
        case let .create(routeID, label, defaultGrant):
            normalized = .create(routeID: routeID, label: try Self.normalizedLabel(label), defaultGrant: defaultGrant)
        case .rotate:
            normalized = target
        }
        let commands = InferenceCredentialCommandStore(authentication: authentication)
        let request = CredentialRequest(groupID: groupID, target: normalized, credential: credential, requestID: requestID)
        let plan = try await planCredentialCommand(request, commands: commands)
        switch plan {
        case let .replay(receipt):
            return receipt
        case let .write(write):
            return try await executeCredentialCommand(write, groupID: groupID, credential: credential, commands: commands)
        }
    }

    private func executeCredentialCommand(
        _ plan: CredentialWrite, groupID: UUID, credential: Data, commands: InferenceCredentialCommandStore
    ) async throws -> Metadata {
        let command = plan.command
        let store = try await plan.route.credentialStore(groupID, command.connectionID)
        let writes = InferenceCredentialWrites(database: database)
        let context = ManagedInferenceCredentialStore.Context(
            groupID: groupID, connectionID: command.connectionID, credentialRevision: command.revisionID, selectionID: command.selectionID
        )
        let confirmed = try await store.reserveAndAdd(
            credential, context: context, registeredRouteID: plan.routeID, writes: writes
        ) {
            // The service's immutable route map resolves the same route that supplied this store.
            // Maintenance checks its exact active registration under lock in reservation and dispatch.
            try await prepareCredentialMaintenance(groupID: groupID, routeID: plan.routeID, defaultGrant: plan.defaultGrant)
        }
        do {
            let current = try await prepareCredentialMaintenance(groupID: groupID, routeID: plan.routeID, defaultGrant: plan.defaultGrant)
            return try await writes.activate(confirmed, registeredRouteID: plan.routeID, authorize: current) { transaction in
                let receipt = try await metadata(groupID: groupID, connectionID: command.connectionID, on: transaction)
                try await commands.complete(command, receipt: receipt, route: plan.route, on: transaction)
                return receipt
            }
        } catch {
            try await writes.recordOrphan(confirmed)
            throw error
        }
    }
}
