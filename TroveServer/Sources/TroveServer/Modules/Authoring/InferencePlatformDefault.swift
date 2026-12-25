//
// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Fluent
import Foundation
import SQLKit


struct InferencePlatformDefault: Decodable, Sendable {
    private enum CodingKeys: String, CodingKey {
        case revision
        case routeID = "route_id"
        case routeGeneration = "route_generation"
    }

    let revision: UUID
    let routeID: String?
    let routeGeneration: Int64?

    static func read(on sql: any SQLDatabase, lockForEligibility: Bool = false) async throws -> Self {
        guard let selection = try await readIfPresent(on: sql, lockForEligibility: lockForEligibility) else {
            throw InferenceConnectionService.Failure.unavailable
        }
        return selection
    }

    static func readIfPresent(on sql: any SQLDatabase, lockForEligibility: Bool) async throws -> Self? {
        let lock: SQLQueryString = lockForEligibility && sql.dialect.name == "postgresql" ? " FOR SHARE" : ""
        return try await sql.raw("""
            SELECT revision, route_id, route_generation FROM inference_platform_default WHERE singleton = 1\(lock)
            """)
            .first(decoding: Self.self)
    }
}


extension InferenceConnectionService {
    struct PlatformDefaultRequest: Sendable {
        let expectedRevision: UUID
        let routeID: String
        let generation: Int64
        let evidenceSHA256: String
        /// A credential that must be unrevoked when the selection commits.
        var credentialID: UUID?
    }

    /// Locks the credential of a reviewed route until the transaction ends and refuses a revoked one. The caller holds the
    /// platform settings row, which other transactions also lock before a credential.
    static func requireUnrevoked(_ credentialID: UUID?, routeID: String, route: Route, on transaction: any Database) async throws {
        guard let credentialID else {
            return
        }
        let reviewed = ReviewedCredentialRoute(id: routeID, generation: route.generation, evidenceSHA256: route.evidenceSHA256)
        _ = try await IntegrationCredentialRepository.lockPlatformCredential(credentialID, target: reviewed.target(), on: transaction)
    }

    func setPlatformDefault(
        _ request: PlatformDefaultRequest, access: PlatformAdministrationAccess
    ) async throws -> InferencePlatformDefault {
        guard let route = configuredRoute(request.routeID), route.generation == request.generation,
              route.evidenceSHA256.utf8.elementsEqual(request.evidenceSHA256.utf8) else { throw Failure.policyChanged }
        return try await database.transaction { transaction in
            try await TeamRows.useReadCommitted(on: transaction)
            guard let sql = transaction as? any SQLDatabase else { throw Failure.unavailable }
            try await InferenceRouteRegistration.lock(request.routeID, on: transaction)
            let actor = try access.currentActor()
            guard try await InferenceRouteRegistration.matches(request.routeID, route, on: sql) else { throw Failure.policyChanged }
            let revision = UUID()
            let priorRevision = request.expectedRevision.uuidString.lowercased()
            let auditedRoute = "\(priorRevision):\(request.routeID):\(route.generation):\(route.evidenceSHA256)"
            let receipt = try await AuditRepository.recordMutation(.init(
                context: actor,
                action: .inferencePlatformDefaultChanged,
                scope: .platform,
                target: .init(id: revision, version: auditedRoute)
            ), on: transaction)
            guard let selection = try await sql.raw("""
                UPDATE inference_platform_default
                SET revision = \(bind: revision), route_id = \(bind: request.routeID), route_generation = \(bind: route.generation),
                    audit_id = \(bind: receipt.id)
                WHERE singleton = 1 AND revision = \(bind: request.expectedRevision)
                RETURNING revision, route_id, route_generation
                """)
                .first(decoding: InferencePlatformDefault.self) else {
                throw ServerError.conflict("Platform inference settings changed. Reload the current selection.")
            }
            try await Self.requireUnrevoked(request.credentialID, routeID: request.routeID, route: route, on: transaction)
            _ = try access.currentActor()
            return selection
        }
    }
}
