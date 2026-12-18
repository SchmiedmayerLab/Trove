// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit


/// Server policy supplies the known routes and provisions group-scoped credential stores.
struct InferenceConnectionService: Sendable {
    enum Failure: Error, Equatable {
        case invalidLabel
        case invalidPrincipalScope
        case policyChanged
        case connectionIDConflict
        case approvalAlreadyPresent
        case checkRateLimited
        case unavailable
    }

    struct Route: Sendable {
        typealias PlatformCredentialVault = @Sendable (UUID) throws -> ManagedCredentialVault
        typealias CredentialStore = @Sendable (_ groupID: UUID, _ connectionID: UUID) async throws -> ManagedInferenceCredentialStore
        typealias CheckSession = @Sendable (
            _ credential: Data, _ outputTokenLimit: Int, _ authorize: @escaping HostedAuthoringDispatchGate.Authorization
        ) throws -> InferenceConnectionCheck.Session

        let generation: Int64
        let revision: String
        let evidenceSHA256: String
        let ownerGroupID: UUID?
        let platformTeams: Set<UUID>
        let model: String?
        let platformCredentialVault: PlatformCredentialVault?
        let teamCredentialStore: CredentialStore?
        /// Uses the reviewed route. Construction performs no provider work.
        let makeCheckSession: CheckSession?
        let hostedAuthoring: HostedAuthoringRoute?

        init(
            generation: Int64,
            revision: String,
            evidenceSHA256: String,
            ownerGroupID: UUID? = nil,
            platformTeams: Set<UUID> = [],
            model: String? = nil,
            makeCheckSession: CheckSession? = nil,
            hostedAuthoring: HostedAuthoringRoute? = nil,
            platformCredentialVault: PlatformCredentialVault? = nil,
            credentialStore: CredentialStore? = nil
        ) {
            self.generation = generation
            self.revision = revision
            self.evidenceSHA256 = evidenceSHA256
            self.ownerGroupID = ownerGroupID
            self.platformTeams = platformTeams
            self.model = model
            self.makeCheckSession = makeCheckSession
            self.hostedAuthoring = hostedAuthoring
            self.platformCredentialVault = platformCredentialVault
            self.teamCredentialStore = credentialStore
        }

        func credentialStore(_ groupID: UUID, _ connectionID: UUID) async throws -> ManagedInferenceCredentialStore {
            guard let teamCredentialStore else { throw Failure.unavailable }
            return try await teamCredentialStore(groupID, connectionID)
        }
    }

    struct ApprovedCredential: Sendable {
        let approvalID: UUID
        let selectionID: UUID?
        let routeID: String
        let routeGeneration: Int64
        let routeRevision: String
        let groupID: UUID
        let connectionID: UUID
        let source: SelectedCredential
    }

    struct PolicyApprovalRequest: Sendable {
        let routeGeneration: Int64
        let routeRevision: String
        let evidenceSHA256: String
        let validUntil: Date
        let allowedActors: [AuditActor]
    }

    struct PolicyApproval: Codable, Sendable {
        enum CodingKeys: String, CodingKey {
            case id
            case routeGeneration = "route_generation"
            case routeRevision = "route_revision"
            case evidenceSHA256 = "evidence_sha256"
            case validFrom = "valid_from"
            case validUntil = "valid_until"
        }

        let id: UUID
        let routeGeneration: Int64
        let routeRevision: String
        let evidenceSHA256: String
        let validFrom: Date
        let validUntil: Date
    }

    private struct Principal: Codable, Sendable {
        let issuer: String
        let subject: String

        init(_ actor: AuditActor) {
            self.issuer = actor.issuer
            self.subject = actor.subject
        }

        func matches(_ actor: AuditActor) -> Bool {
            issuer.utf8.elementsEqual(actor.issuer.utf8) && subject.utf8.elementsEqual(actor.subject.utf8)
        }
    }

    struct ConnectionRegistration: Sendable {
        let groupID: UUID
        let routeID: String
        let label: String
        let defaultGrant: DefaultGrant?
    }

    let database: any Database
    let authorization: AuthorizationService
    let routes: [Data: Route]
    let platformCredentialRole: String?

    init(database: any Database, authorization: AuthorizationService, routes: [Data: Route], platformCredentialRole: String? = nil) {
        self.database = database
        self.authorization = authorization
        self.routes = routes
        self.platformCredentialRole = platformCredentialRole
    }

    func configuredRoute(_ routeID: String) -> Route? {
        routes[Data(routeID.utf8)]
    }

    func configuredRoute(_ routeID: String, for groupID: UUID) -> Route? {
        guard let route = configuredRoute(routeID),
              route.ownerGroupID.map({ $0 == groupID }) ?? true,
              route.platformTeams.isEmpty || route.platformTeams.contains(groupID) else {
            return nil
        }
        return route
    }

    /// A process with a stale configuration must not start serving hosted routes.
    func validateRouteRegistrations() async throws {
        guard let sql = database as? any SQLDatabase else { throw Failure.unavailable }
        for (bytes, route) in routes {
            guard let id = String(data: bytes, encoding: .utf8),
                  try await InferenceRouteRegistration.matches(id, route, on: sql) else { throw Failure.policyChanged }
        }
    }

    func authorizedGroupAccess(
        _ permission: InferenceConnectionAccess.Permission, groupID: UUID
    ) async throws -> InferenceConnectionAccess {
        let access = try await authorization.prepareInferenceConnectionAccess(permission, groupID: groupID)
        _ = try await database.transaction { transaction in
            try await TeamRows.useReadCommitted(on: transaction)
            return try await authorization.authorizeInferenceConnection(access, permission: permission, groupID: groupID, on: transaction)
        }
        return access
    }

    /// New connections stay ineligible until a credential and a separate policy approval are committed.
    func create(groupID: UUID, routeID: String, label: String, defaultGrant: DefaultGrant? = nil) async throws -> UUID {
        let label = try Self.normalizedLabel(label)
        let access = try await authorization.prepareInferenceConnectionAccess(.manageCredentials, groupID: groupID)
        return try await database.transaction { transaction in
            try await TeamRows.useReadCommitted(on: transaction)
            let actor = try await authorizeCredentialMaintenance(
                access, groupID: groupID, routeID: routeID, defaultGrant: defaultGrant, on: transaction
            )
            let registration = ConnectionRegistration(groupID: groupID, routeID: routeID, label: label, defaultGrant: defaultGrant)
            return try await insertConnection(registration, actor: actor, on: transaction)
        }
    }

    func insertConnection(
        _ registration: ConnectionRegistration,
        actor: AuditEvent.Context,
        on transaction: any Database
    ) async throws -> UUID {
        let (groupID, routeID) = (registration.groupID, registration.routeID)
        guard transaction.inTransaction, let sql = transaction as? any SQLDatabase,
              let route = configuredRoute(routeID, for: groupID) else { throw Failure.unavailable }
        try await InferenceRouteRegistration.lock(routeID, on: transaction)
        guard try await InferenceRouteRegistration.matches(routeID, route, on: sql) else { throw Failure.unavailable }
        try await Self.requireTeamRoute(routeID, route: route, groupID: groupID, defaultGrant: registration.defaultGrant, on: sql)
        return try await insertConnectionWithLockedRoute(registration, actor: actor, on: transaction, id: UUID(), creationBinding: nil)
    }

    /// Returns a local revision only. The secret and its managed locator stay inside the credential boundary.
    func rotate(groupID: UUID, connectionID: UUID, credential: Data) async throws -> UUID {
        let access = try await authorization.prepareInferenceConnectionAccess(.manageCredentials, groupID: groupID)
        let connection = try await database.transaction { transaction in
            try await TeamRows.useReadCommitted(on: transaction)
            guard let sql = transaction as? any SQLDatabase else { throw Failure.unavailable }
            _ = try await authorization.authorizeInferenceConnection(access, permission: .manageCredentials, groupID: groupID, on: transaction)
            let connection = try await sql.raw("""
                SELECT route_id, disabled_at, default_revision, default_grant_sequence, credential_selection_audit_id
                FROM inference_connections WHERE id = \(bind: connectionID) AND group_id = \(bind: groupID) AND disabled_at IS NULL
                    AND platform_assignment_id IS NULL
                """)
                .first(decoding: Connection.self)
            guard let connection else { throw Failure.unavailable }
            return connection
        }
        let routeID = connection.routeID
        guard let route = configuredRoute(routeID, for: groupID) else { throw Failure.unavailable }
        let store = try await route.credentialStore(groupID, connectionID)
        let revision = UUID()
        let context = ManagedInferenceCredentialStore.Context(
            groupID: groupID, connectionID: connectionID, credentialRevision: revision, selectionID: connection.selectionID
        )
        let writes = InferenceCredentialWrites(database: database)
        let confirmed = try await store.reserveAndAdd(
            credential, context: context, registeredRouteID: routeID, writes: writes
        ) {
            try await prepareCredentialMaintenance(groupID: groupID, routeID: routeID, defaultGrant: connection.defaultGrant)
        }
        do {
            let current = try await prepareCredentialMaintenance(groupID: groupID, routeID: routeID, defaultGrant: connection.defaultGrant)
            try await writes.activate(confirmed, registeredRouteID: routeID, authorize: current)
        } catch {
            try await writes.recordOrphan(confirmed)
            throw error
        }
        return revision
    }

    func disable(groupID: UUID, connectionID: UUID) async throws {
        let access = try await authorizedGroupAccess(.manageCredentials, groupID: groupID)
        try await database.transaction { transaction in
            try await TeamRows.useReadCommitted(on: transaction)
            guard let sql = transaction as? any SQLDatabase else { throw Failure.unavailable }
            _ = try await Self.lockConnection(groupID: groupID, connectionID: connectionID, on: sql)
            let current = try await authorization.refreshInferenceConnectionAccess(access)
            let actor = try await authorization.authorizeInferenceConnection(
                current, permission: .manageCredentials, groupID: groupID, on: transaction
            )
            let now = Date()
            let changed = try await sql.raw("""
                UPDATE inference_connections SET disabled_at = \(bind: now)
                WHERE id = \(bind: connectionID) AND group_id = \(bind: groupID) AND disabled_at IS NULL
                RETURNING id
                """)
                .first()
            guard changed != nil else { throw Failure.unavailable }
            try await AuditRepository.recordMutation(.init(
                context: actor, action: .inferenceConnectionDisabled, scope: .group(groupID: groupID), target: .init(id: connectionID)
            ), on: transaction)
        }
    }
}


extension InferenceConnectionService {
    struct Connection: Decodable {
        enum CodingKeys: String, CodingKey {
            case routeID = "route_id"
            case disabledAt = "disabled_at"
            case platformAssignmentID = "platform_assignment_id"
            case platformVersionID = "platform_version_id"
            case selectionID = "credential_selection_audit_id"
            case defaultRevision = "default_revision"
            case defaultSequence = "default_grant_sequence"
        }

        let routeID: String
        let disabledAt: Date?
        let platformAssignmentID: UUID?
        let platformVersionID: UUID?
        let selectionID: UUID?
        let defaultRevision: UUID?
        let defaultSequence: Int64?

        var defaultGrant: DefaultGrant? {
            guard let defaultRevision, let defaultSequence else {
                return nil
            }
            return .init(revision: defaultRevision, sequence: defaultSequence)
        }
    }

    static func normalizedLabel(_ label: String) throws -> String {
        let normalized = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...120).contains(normalized.utf8.count) else { throw Failure.invalidLabel }
        return normalized
    }

    private static func encodePrincipalScope(_ allowedActors: [AuditActor]) throws -> String {
        guard (1...32).contains(allowedActors.count),
              allowedActors.allSatisfy({
                  (1...2048).contains($0.issuer.utf8.count) && (1...255).contains($0.subject.utf8.count)
              }) else { throw Failure.invalidPrincipalScope }
        let bytes = try JSONEncoder().encode(allowedActors.map(Principal.init))
        guard bytes.count <= 16_384 else { throw Failure.invalidPrincipalScope }
        return String(decoding: bytes, as: UTF8.self)
    }

    static func lockConnection(groupID: UUID, connectionID: UUID, on sql: any SQLDatabase) async throws -> Connection {
        let connection = try await sql.raw("""
            UPDATE inference_connections SET disabled_at = disabled_at
            WHERE id = \(bind: connectionID) AND group_id = \(bind: groupID)
            RETURNING route_id, disabled_at, default_revision, default_grant_sequence,
                platform_assignment_id, platform_version_id, credential_selection_audit_id
            """)
            .first(decoding: Connection.self)
        guard let connection else { throw Failure.unavailable }
        return connection
    }

    private static func insertApproval(
        _ approval: PolicyApproval, connectionID: UUID, principalScope: String, on sql: any SQLDatabase
    ) async throws {
        let inserted = try await sql.raw("""
            INSERT INTO inference_connection_approvals (
                id, connection_id, route_generation, route_revision, purpose, evidence_sha256, valid_from, valid_until, principal_scope
            )
            SELECT \(bind: approval.id), id, \(bind: approval.routeGeneration), \(bind: approval.routeRevision), 'questionnaire-authoring', \(bind: approval.evidenceSHA256),
                \(bind: approval.validFrom), \(bind: approval.validUntil), \(bind: principalScope)
            FROM inference_connections
            WHERE id = \(bind: connectionID) AND NOT EXISTS (
                SELECT 1 FROM inference_connection_approvals AS existing
                WHERE existing.connection_id = inference_connections.id
                    AND existing.route_generation = \(bind: approval.routeGeneration)
                    AND existing.revoked_at IS NULL AND existing.valid_until > \(bind: approval.validFrom)
            )
            RETURNING id
            """)
            .first()
        guard inserted != nil else { throw Failure.approvalAlreadyPresent }
    }

    func prepareCredentialMaintenance(
        groupID: UUID, routeID: String, defaultGrant: DefaultGrant?
    ) async throws -> InferenceCredentialWrites.Authorization {
        let access = try await authorization.prepareInferenceConnectionAccess(.manageCredentials, groupID: groupID)
        return { transaction, group in
            try await authorizeCredentialMaintenance(access, groupID: group, routeID: routeID, defaultGrant: defaultGrant, on: transaction)
        }
    }

    func authorizeCredentialMaintenance(
        _ access: InferenceConnectionAccess,
        groupID: UUID,
        routeID: String,
        defaultGrant: DefaultGrant?,
        on transaction: any Database,
        refresh: Bool = true
    ) async throws -> AuditEvent.Context {
        guard let sql = transaction as? any SQLDatabase, let route = configuredRoute(routeID, for: groupID) else { throw Failure.unavailable }
        try await InferenceRouteRegistration.lock(routeID, on: transaction)
        guard try await InferenceRouteRegistration.matches(routeID, route, on: sql) else { throw Failure.policyChanged }
        try await Self.requireTeamRoute(routeID, route: route, groupID: groupID, defaultGrant: defaultGrant, on: sql)
        let current = refresh ? try await authorization.refreshInferenceConnectionAccess(access) : access
        return try await authorization.authorizeInferenceConnection(current, permission: .manageCredentials, groupID: groupID, on: transaction)
    }

    /// Approval binds the current deployment policy and can only be granted separately from credential management.
    func approvePolicy(groupID: UUID, connectionID: UUID, request: PolicyApprovalRequest) async throws -> PolicyApproval {
        let access = try await authorizedGroupAccess(.approvePolicy, groupID: groupID)
        let principalScope = try Self.encodePrincipalScope(request.allowedActors)
        let approvalID = UUID()
        return try await database.transaction { transaction in
            try await TeamRows.useReadCommitted(on: transaction)
            guard let sql = transaction as? any SQLDatabase else { throw Failure.unavailable }
            let connection = try await Self.lockConnection(groupID: groupID, connectionID: connectionID, on: sql)
            try await InferenceRouteRegistration.lock(connection.routeID, on: transaction)
            let settings = try await InferencePlatformDefault.read(on: sql, lockForEligibility: true)
            let current = try await authorization.refreshInferenceConnectionAccess(access)
            let actor = try await authorization.authorizeInferenceConnection(current, permission: .approvePolicy, groupID: groupID, on: transaction)
            guard connection.disabledAt == nil, let route = configuredRoute(connection.routeID, for: groupID) else { throw Failure.unavailable }
            guard route.generation == request.routeGeneration,
                  route.revision.utf8.elementsEqual(request.routeRevision.utf8),
                  route.evidenceSHA256.utf8.elementsEqual(request.evidenceSHA256.utf8),
                  try await InferenceRouteRegistration.matches(connection.routeID, route, on: sql) else { throw Failure.policyChanged }
            try await settings.requireTeamRoute(connection.routeID, route: route, groupID: groupID, defaultGrant: connection.defaultGrant, on: sql)
            let now = Date()
            let validUntil = request.validUntil
            guard validUntil > now, validUntil.timeIntervalSinceReferenceDate.isFinite else { throw Failure.unavailable }
            let approval = PolicyApproval(
                id: approvalID,
                routeGeneration: route.generation,
                routeRevision: route.revision,
                evidenceSHA256: route.evidenceSHA256,
                validFrom: now,
                validUntil: validUntil
            )
            try await Self.insertApproval(approval, connectionID: connectionID, principalScope: principalScope, on: sql)
            try await AuditRepository.recordMutation(.init(
                context: actor,
                action: .inferencePolicyApproved,
                scope: .group(groupID: groupID),
                target: .init(id: approvalID, version: route.revision)
            ), on: transaction)
            return approval
        }
    }

    func revokePolicy(groupID: UUID, connectionID: UUID, approvalID: UUID) async throws {
        let access = try await authorizedGroupAccess(.approvePolicy, groupID: groupID)
        try await database.transaction { transaction in
            try await TeamRows.useReadCommitted(on: transaction)
            guard let sql = transaction as? any SQLDatabase else { throw Failure.unavailable }
            _ = try await Self.lockConnection(groupID: groupID, connectionID: connectionID, on: sql)
            let current = try await authorization.refreshInferenceConnectionAccess(access)
            let actor = try await authorization.authorizeInferenceConnection(current, permission: .approvePolicy, groupID: groupID, on: transaction)
            let revoked = try await sql.raw("""
                UPDATE inference_connection_approvals SET revoked_at = \(bind: Date())
                WHERE id = \(bind: approvalID) AND connection_id = \(bind: connectionID) AND revoked_at IS NULL
                RETURNING id
                """)
                .first()
            guard revoked != nil else { throw Failure.unavailable }
            try await AuditRepository.recordMutation(.init(
                context: actor, action: .inferencePolicyRevoked, scope: .group(groupID: groupID), target: .init(id: approvalID)
            ), on: transaction)
        }
    }

    /// The caller holds its study/job claim transaction and rechecks the authoring grant after contention.
    /// The connection row remains locked through that claim's disclosure audit and commit.
    func approvedCredential(
        groupID: UUID,
        connectionID: UUID,
        on transaction: any Database,
        authorize: @Sendable (_ database: any Database, _ refreshAuthority: Bool) async throws -> AuditEvent.Context
    ) async throws -> ApprovedCredential {
        guard transaction.inTransaction, let sql = transaction as? any SQLDatabase else { throw Failure.unavailable }
        let selected = await Result {
            let connection = try await Self.lockConnection(groupID: groupID, connectionID: connectionID, on: sql)
            try await InferenceRouteRegistration.lock(connection.routeID, on: transaction)
            guard connection.disabledAt == nil,
                  let route = configuredRoute(connection.routeID, for: groupID),
                  try await InferenceRouteRegistration.matches(connection.routeID, route, on: sql) else { throw Failure.unavailable }
            try await Self.requireTeamRoute(connection.routeID, route: route, groupID: groupID, defaultGrant: connection.defaultGrant, on: sql)
            let source = try await Self.activeCredential(connection, target: (groupID, connectionID), route: route, on: transaction, sql: sql)
            return (connection, route, source)
        }
        let authoringActor = try await authorize(transaction, true)
        let (connection, route, source) = try selected.get()
        let principal = authoringActor.delegationID == nil ? authoringActor.actor : authoringActor.initiator
        guard let principal else { throw Failure.unavailable }
        let now = Date()
        let locks: SQLQueryString = sql.dialect.name == "postgresql" ? "FOR SHARE OF approval NOWAIT" : ""
        let matches = try await sql.raw("""
            SELECT approval.id, approval.principal_scope FROM inference_connection_approvals AS approval
            WHERE approval.connection_id = \(bind: connectionID) AND approval.purpose = 'questionnaire-authoring'
                AND approval.route_generation = \(bind: route.generation)
                AND approval.route_revision = \(bind: route.revision) AND approval.evidence_sha256 = \(bind: route.evidenceSHA256)
                AND approval.valid_from <= \(bind: now) AND approval.valid_until > \(bind: now)
                AND approval.revoked_at IS NULL
            LIMIT 2 \(locks)
            """)
            .all()
        guard matches.count == 1, let match = matches.first,
              let scope = try? match.decode(column: "principal_scope", as: String.self),
              let allowed = try? JSONDecoder().decode([Principal].self, from: Data(scope.utf8)),
              allowed.contains(where: { $0.matches(principal) }) else { throw Failure.unavailable }
        return ApprovedCredential(
            approvalID: try match.decode(column: "id", as: UUID.self),
            selectionID: connection.selectionID,
            routeID: connection.routeID,
            routeGeneration: route.generation,
            routeRevision: route.revision,
            groupID: groupID,
            connectionID: connectionID,
            source: source
        )
    }
}
