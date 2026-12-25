//
// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Fluent
import Foundation
import SQLKit


struct InferencePlatformDefaultEligibility: Decodable, Sendable {
    let sequence: Int64
    let eligible: Bool

    static func read(groupID: UUID, defaultRevision: UUID, on sql: any SQLDatabase) async throws -> Self {
        try await sql.raw("""
            SELECT sequence, eligible FROM inference_platform_default_eligibility
            WHERE default_revision = \(bind: defaultRevision) AND group_id = \(bind: groupID)
            ORDER BY sequence DESC LIMIT 1
            """)
            .first(decoding: Self.self) ?? .init(sequence: 0, eligible: false)
    }
}


extension InferencePlatformDefault {
    func requireTeamRoute(
        _ routeID: String,
        route: InferenceConnectionService.Route,
        groupID: UUID,
        defaultGrant: InferenceConnectionService.DefaultGrant?,
        on sql: any SQLDatabase
    ) async throws {
        let isDefault = self.routeID?.utf8.elementsEqual(routeID.utf8) == true
        guard isDefault || defaultGrant != nil || !route.platformTeams.isEmpty else {
            return
        }
        guard let defaultGrant else { throw InferenceConnectionService.Failure.unavailable }
        try await requireGrant(defaultGrant, routeID: routeID, generation: route.generation, groupID: groupID, on: sql)
    }

    func requireGrant(
        _ grant: InferenceConnectionService.DefaultGrant, routeID: String, generation: Int64, groupID: UUID, on sql: any SQLDatabase
    ) async throws {
        guard self.routeID?.utf8.elementsEqual(routeID.utf8) == true, routeGeneration == generation, revision == grant.revision else {
            throw InferenceConnectionService.Failure.unavailable
        }
        let eligibility = try await InferencePlatformDefaultEligibility.read(groupID: groupID, defaultRevision: revision, on: sql)
        guard eligibility.eligible, eligibility.sequence == grant.sequence else { throw InferenceConnectionService.Failure.unavailable }
    }
}


extension InferenceConnectionService {
    struct DefaultGrant: Equatable, Sendable {
        let revision: UUID
        let sequence: Int64
    }

    struct PlatformDefaultEligibilityRequest: Sendable {
        let groupID: UUID
        let defaultRevision: UUID
        let expectedSequence: Int64
        let eligible: Bool
        /// A credential that must be unrevoked when the change commits.
        var credentialID: UUID?
    }

    private static func recordDefaultEligibility(
        _ request: PlatformDefaultEligibilityRequest,
        actor: AuditEvent.Context,
        access: PlatformAdministrationAccess,
        on transaction: any Database,
        sql: any SQLDatabase
    ) async throws -> InferencePlatformDefaultEligibility {
        let current = try await InferencePlatformDefaultEligibility.read(groupID: request.groupID, defaultRevision: request.defaultRevision, on: sql)
        guard current.sequence == request.expectedSequence else {
            throw ServerError.conflict("Team access changed. Reload its current settings.")
        }
        guard current.eligible != request.eligible else {
            _ = try access.currentActor()
            return current
        }
        let (sequence, overflow) = current.sequence.addingReportingOverflow(1)
        guard !overflow else { throw Failure.unavailable }
        let revision = request.defaultRevision.uuidString.lowercased()
        let change = request.eligible ? "granted" : "revoked"
        let receipt = try await AuditRepository.recordMutation(.init(
            context: actor,
            action: .inferenceDefaultEligibilityChanged,
            scope: .platform,
            target: .init(id: request.groupID, version: "\(revision):\(sequence):\(change)")
        ), on: transaction)
        try await sql.raw("""
            INSERT INTO inference_platform_default_eligibility (default_revision, group_id, sequence, eligible, audit_id)
            VALUES (\(bind: request.defaultRevision), \(bind: request.groupID), \(bind: sequence), \(bind: request.eligible), \(bind: receipt.id))
            """)
            .run()
        _ = try access.currentActor()
        return .init(sequence: sequence, eligible: request.eligible)
    }

    /// The caller holds the route registration lock before sharing the settings row.
    static func requireTeamRoute(
        _ routeID: String, route: Route, groupID: UUID, defaultGrant: DefaultGrant?, on sql: any SQLDatabase, lockSettings: Bool = true
    ) async throws {
        let settings = try await InferencePlatformDefault.read(on: sql, lockForEligibility: lockSettings)
        try await settings.requireTeamRoute(routeID, route: route, groupID: groupID, defaultGrant: defaultGrant, on: sql)
    }

    func setPlatformDefaultEligibility(
        _ request: PlatformDefaultEligibilityRequest, access: PlatformAdministrationAccess
    ) async throws -> InferencePlatformDefaultEligibility {
        try await database.transaction { transaction in
            try await TeamRows.useReadCommitted(on: transaction)
            guard let sql = transaction as? any SQLDatabase else { throw Failure.unavailable }
            let groupLock: SQLQueryString = sql.dialect.name == "postgresql" ? " FOR KEY SHARE" : ""
            let team = try await sql.raw("SELECT id FROM groups WHERE id = \(bind: request.groupID)\(groupLock)").first()
            _ = try access.currentActor()
            guard team != nil else { throw ServerError.notFound("Team not found") }
            let selected = try await InferencePlatformDefault.read(on: sql)
            guard selected.revision == request.defaultRevision, let routeID = selected.routeID, let route = configuredRoute(routeID),
                  selected.routeGeneration == route.generation else { throw Failure.policyChanged }
            if request.eligible, configuredRoute(routeID, for: request.groupID) == nil {
                throw Failure.policyChanged
            }
            try await InferenceRouteRegistration.lock(routeID, on: transaction)
            let lock: SQLQueryString = sql.dialect.name == "postgresql" ? " FOR UPDATE" : ""
            let currentSettings = try await sql.raw("""
                SELECT revision FROM inference_platform_default
                WHERE singleton = 1 AND revision = \(bind: request.defaultRevision)\(lock)
                """)
                .first()
            let actor = try access.currentActor()
            guard currentSettings != nil, try await InferenceRouteRegistration.matches(routeID, route, on: sql) else {
                throw Failure.policyChanged
            }
            try await Self.requireUnrevoked(request.credentialID, routeID: routeID, route: route, on: transaction)
            return try await Self.recordDefaultEligibility(request, actor: actor, access: access, on: transaction, sql: sql)
        }
    }
}
