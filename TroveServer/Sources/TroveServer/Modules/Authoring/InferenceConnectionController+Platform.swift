// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import SQLKit
import TroveAPIServer


extension Controller {
    private struct DefaultTeamRow: Decodable {
        private enum CodingKeys: String, CodingKey {
            case groupID = "group_id"
            case name, sequence, eligible
            case routeID = "route_id"
            case generation
            case routeRevision = "route_revision"
            case evidenceSHA256 = "evidence_sha256"
        }

        let groupID: UUID?
        let name: String?
        let sequence: Int64
        let eligible: Bool
        let routeID: String
        let generation: Int64
        let routeRevision: String
        let evidenceSHA256: String
    }

    private struct GroupRouteRow: Decodable {
        private enum CodingKeys: String, CodingKey {
            case routeID = "route_id"
            case generation, revision
            case evidenceSHA256 = "evidence_sha256"
            case defaultRouteID = "default_route_id"
            case defaultGeneration = "default_generation"
            case defaultRevision = "default_revision"
            case grantSequence = "grant_sequence"
        }

        let routeID: String
        let generation: Int64
        let revision: String
        let evidenceSHA256: String
        let defaultRouteID: String?
        let defaultGeneration: Int64?
        let defaultRevision: UUID
        let grantSequence: Int64?
    }

    static func defaultGrantSequence(_ value: String) throws -> Int64 {
        guard let sequence = Int64(value), sequence >= 0, String(sequence) == value else {
            throw ServerError.badRequest("Invalid inference default grant sequence")
        }
        return sequence
    }

    static func connectionDefaultGrant(
        _ grant: Components.Schemas.InferenceDefaultGrant?, groupID: UUID
    ) throws -> InferenceConnectionService.DefaultGrant? {
        guard let grant else {
            return nil
        }
        let sequence = try Self.defaultGrantSequence(grant.grantSequence)
        guard try Self.inferenceID(grant.groupId) == groupID, sequence > 0 else {
            throw ServerError.badRequest("An active inference default grant for this team is required")
        }
        return .init(revision: try Self.inferenceID(grant.defaultRevision), sequence: sequence)
    }

    private static func defaultResponse(_ settings: InferencePlatformDefault) -> Components.Schemas.PlatformInferenceDefault {
        let selection: Components.Schemas.PlatformInferenceRouteSelection?
        if let id = settings.routeID, let generation = settings.routeGeneration {
            selection = .init(routeId: id, routeGeneration: String(generation))
        } else {
            selection = nil
        }
        return .init(revision: settings.revision.uuidString, selection: selection)
    }

    private static func defaultTeamPage(
        revision: UUID, afterGroupID: UUID?, limit: Int, service: InferenceConnectionService, on sql: any SQLDatabase
    ) async throws -> Components.Schemas.PlatformInferenceDefaultTeamPage {
        let cursor: SQLQueryString = if let afterGroupID { "WHERE id > \(bind: afterGroupID)" } else { "" }
        // One statement binds the roster and its grants to the same selected revision.
        // The outer join distinguishes an empty team page from a stale selection.
        let rows = try await sql.raw("""
            SELECT team.id AS group_id, team.name, COALESCE(grant_state.sequence, 0) AS sequence,
                COALESCE(grant_state.eligible, FALSE) AS eligible, registration.route_id,
                CAST(registration.generation AS BIGINT) AS generation, registration.route_revision, registration.evidence_sha256
            FROM inference_platform_default AS settings
            JOIN inference_route_registrations AS registration
                ON registration.route_id = settings.route_id AND registration.generation = settings.route_generation AND NOT registration.retired
            LEFT JOIN (
                SELECT id, name FROM groups \(cursor) ORDER BY id LIMIT \(bind: limit + 1)
            ) AS team ON TRUE
            LEFT JOIN inference_platform_default_eligibility AS grant_state
                ON grant_state.default_revision = settings.revision AND grant_state.group_id = team.id
               AND grant_state.sequence = (
                    SELECT MAX(history.sequence) FROM inference_platform_default_eligibility AS history
                    WHERE history.default_revision = settings.revision AND history.group_id = team.id
               )
            WHERE settings.singleton = 1 AND settings.revision = \(bind: revision) AND settings.route_id IS NOT NULL
            ORDER BY team.id
            """)
            .all(decoding: DefaultTeamRow.self)
        guard let first = rows.first, let route = service.configuredRoute(first.routeID), route.generation == first.generation,
              route.revision.utf8.elementsEqual(first.routeRevision.utf8), route.evidenceSHA256.utf8.elementsEqual(first.evidenceSHA256.utf8) else {
            throw ServerError.conflict("Platform inference settings changed. Reload the current selection.")
        }
        let teams = rows.prefix(limit).compactMap { row -> Components.Schemas.PlatformInferenceDefaultTeam? in
            guard let groupID = row.groupID, let name = row.name else {
                return nil
            }
            return .init(groupId: groupID.uuidString, name: name, grantSequence: String(row.sequence), eligible: row.eligible)
        }
        return .init(defaultRevision: revision.uuidString, nextAfterGroupId: rows.count > limit ? teams.last?.groupId : nil, teams: teams)
    }

    private static func groupInferenceRoutes(
        service: InferenceConnectionService, groupID: UUID, on sql: any SQLDatabase
    ) async throws -> [Components.Schemas.GroupInferenceRoute] {
        let rows = try await sql.raw("""
            SELECT registration.route_id, CAST(registration.generation AS BIGINT) AS generation,
                registration.route_revision AS revision, registration.evidence_sha256,
                settings.route_id AS default_route_id, CAST(settings.route_generation AS BIGINT) AS default_generation,
                settings.revision AS default_revision, grant_state.sequence AS grant_sequence
            FROM inference_platform_default AS settings
            CROSS JOIN inference_route_registrations AS registration
            LEFT JOIN inference_platform_default_eligibility AS grant_state
                ON grant_state.default_revision = settings.revision AND grant_state.group_id = \(bind: groupID) AND grant_state.eligible
               AND grant_state.sequence = (
                    SELECT MAX(history.sequence) FROM inference_platform_default_eligibility AS history
                    WHERE history.default_revision = settings.revision AND history.group_id = \(bind: groupID)
               )
            WHERE settings.singleton = 1 AND NOT registration.retired
            """)
            .all(decoding: GroupRouteRow.self)
        return rows.sorted { $0.routeID.utf8.lexicographicallyPrecedes($1.routeID.utf8) }.compactMap { row in
            guard let route = service.configuredRoute(row.routeID, for: groupID), let model = route.model, route.generation == row.generation,
                  route.revision.utf8.elementsEqual(row.revision.utf8), route.evidenceSHA256.utf8.elementsEqual(row.evidenceSHA256.utf8) else {
                return nil
            }
            let grant: Components.Schemas.InferenceDefaultGrant?
            if row.defaultRouteID?.utf8.elementsEqual(row.routeID.utf8) == true {
                guard row.defaultGeneration == row.generation, let sequence = row.grantSequence else {
                    return nil
                }
                grant = .init(groupId: groupID.uuidString, defaultRevision: row.defaultRevision.uuidString, grantSequence: String(sequence))
            } else {
                guard route.platformTeams.isEmpty else {
                    return nil
                }
                grant = nil
            }
            return .init(
                routeId: row.routeID,
                model: model,
                routeGeneration: String(row.generation),
                evidenceSHA256: row.evidenceSHA256,
                defaultGrant: grant
            )
        }
    }

    private func platformInferenceOperation<Value>(
        _ operation: (InferenceConnectionService, PlatformAdministrationAccess) async throws -> Value
    ) async throws -> Value {
        _ = try AuthContext.requireCurrent()
        guard inferenceConnections?.platformAdminRole != nil else { throw ServerError.forbidden }
        return try await inferenceOperation(platform: true) { runtime in
            let access = try await runtime.service.authorization.preparePlatformAdministration(role: runtime.platformAdminRole)
            return try await operation(runtime.service, access)
        }
    }

    func listGroupInferenceRoutes(_ input: Operations.ListGroupInferenceRoutes.Input) async throws -> Operations.ListGroupInferenceRoutes.Output {
        try await inferenceOperation { runtime in
            let groupID = try Self.inferenceID(input.path.groupId)
            let service = runtime.service
            let access = try await service.authorization.prepareInferenceConnectionAccess(.manageCredentials, groupID: groupID)
            let routes = try await service.database.transaction { transaction in
                try await TeamRows.useReadCommitted(on: transaction)
                _ = try await service.authorization.authorizeInferenceConnection(
                    access, permission: .manageCredentials, groupID: groupID, on: transaction
                )
                guard let sql = transaction as? any SQLDatabase else { throw InferenceConnectionService.Failure.unavailable }
                return try await Self.groupInferenceRoutes(service: service, groupID: groupID, on: sql)
            }
            return .ok(.init(headers: .init(cacheControl: .noStore), body: .json(routes)))
        }
    }

    func listPlatformInferenceRoutes(
        _ input: Operations.ListPlatformInferenceRoutes.Input
    ) async throws -> Operations.ListPlatformInferenceRoutes.Output {
        try await platformInferenceOperation { service, access in
            guard let sql = service.database as? any SQLDatabase else { throw InferenceConnectionService.Failure.unavailable }
            var routes: [Components.Schemas.PlatformInferenceRoutes.RoutesPayloadPayload] = []
            for (key, route) in service.routes.sorted(by: { $0.key.lexicographicallyPrecedes($1.key) }) {
                guard let id = String(data: key, encoding: .utf8), let model = route.model else {
                    throw InferenceConnectionService.Failure.unavailable
                }
                let active = try await InferenceRouteRegistration.matches(id, route, on: sql)
                routes.append(.init(
                    routeId: id,
                    routeGeneration: String(route.generation),
                    routeRevision: route.revision,
                    evidenceSHA256: route.evidenceSHA256,
                    model: model,
                    active: active
                ))
            }
            let settings = try await InferencePlatformDefault.read(on: sql)
            _ = try access.currentActor()
            return .ok(.init(
                headers: .init(cacheControl: .noStore),
                body: .json(.init(defaultSettings: Self.defaultResponse(settings), routes: routes))
            ))
        }
    }

    func setPlatformInferenceDefaultRoute(
        _ input: Operations.SetPlatformInferenceDefaultRoute.Input
    ) async throws -> Operations.SetPlatformInferenceDefaultRoute.Output {
        try await platformInferenceOperation { service, access in
            guard case .json(let body) = input.body else { throw ServerError.jsonBodyRequired }
            guard let generation = Int64(body.selection.routeGeneration), generation > 0,
                  String(generation) == body.selection.routeGeneration else {
                throw ServerError.badRequest("Invalid inference route generation")
            }
            let settings = try await service.setPlatformDefault(.init(
                expectedRevision: Self.inferenceID(body.expectedRevision),
                routeID: body.selection.routeId,
                generation: generation,
                evidenceSHA256: body.evidenceSHA256
            ), access: access)
            return .ok(.init(headers: .init(cacheControl: .noStore), body: .json(Self.defaultResponse(settings))))
        }
    }

    func listPlatformInferenceDefaultTeams(
        _ input: Operations.ListPlatformInferenceDefaultTeams.Input
    ) async throws -> Operations.ListPlatformInferenceDefaultTeams.Output {
        try await platformInferenceOperation { service, access in
            let revision = try Self.inferenceID(input.query.defaultRevision)
            let afterGroupID = try input.query.afterGroupId.map(Self.inferenceID)
            let limit = input.query.limit ?? 50
            guard (1...100).contains(limit) else { throw ServerError.badRequest("Invalid team page size") }
            guard let sql = service.database as? any SQLDatabase else { throw InferenceConnectionService.Failure.unavailable }
            let page = try await Self.defaultTeamPage(revision: revision, afterGroupID: afterGroupID, limit: limit, service: service, on: sql)
            _ = try access.currentActor()
            return .ok(.init(headers: .init(cacheControl: .noStore), body: .json(page)))
        }
    }

    func setPlatformInferenceDefaultEligibility(
        _ input: Operations.SetPlatformInferenceDefaultEligibility.Input
    ) async throws -> Operations.SetPlatformInferenceDefaultEligibility.Output {
        try await platformInferenceOperation { service, access in
            guard case .json(let body) = input.body else { throw ServerError.jsonBodyRequired }
            let revision = try Self.inferenceID(body.expectedRevision)
            let sequence = try Self.defaultGrantSequence(body.expectedGrantSequence)
            let state = try await service.setPlatformDefaultEligibility(.init(
                groupID: Self.inferenceID(input.path.groupId), defaultRevision: revision, expectedSequence: sequence, eligible: body.eligible
            ), access: access)
            return .ok(.init(headers: .init(cacheControl: .noStore), body: .json(.init(
                defaultRevision: revision.uuidString, grantSequence: String(state.sequence), eligible: state.eligible
            ))))
        }
    }
}
