// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import TroveAPIServer


extension Controller {
    private static func reviewedCredentialRoute(
        _ input: Components.Schemas.InferenceCredentialRoute
    ) throws -> InferenceConnectionService.ReviewedCredentialRoute {
        let generation = try defaultGrantSequence(input.routeGeneration)
        guard generation > 0 else { throw ServerError.badRequest("Invalid inference route generation") }
        return .init(id: input.routeId, generation: generation, evidenceSHA256: input.evidenceSHA256)
    }

    private static func credentialPage(after: String?, limit: Int?) throws -> InferenceConnectionService.CredentialPage {
        let count = limit ?? 50
        guard (1...100).contains(count) else { throw ServerError.badRequest("Invalid credential page size") }
        return try .init(after: after.map(Self.inferenceID), limit: count)
    }

    private static func platformCredentialMetadata(
        _ row: InferenceConnectionService.PlatformCredentialMetadata
    ) throws -> Components.Schemas.PlatformInferenceCredentialMetadata {
        let revision = row.targetRevision.split(separator: ":", maxSplits: 1)
        guard revision.count == 2, let generation = Int64(revision[0]), generation > 0, String(generation) == revision[0] else {
            throw InferenceConnectionService.Failure.unavailable
        }
        return .init(
            id: row.id.uuidString,
            label: row.label,
            route: .init(routeId: row.routeID, routeGeneration: String(generation), evidenceSHA256: String(revision[1])),
            activeVersionId: row.activeVersionID?.uuidString,
            pendingVersionId: row.pendingVersionID?.uuidString,
            revoked: row.revoked
        )
    }

    private func platformCredentialOperation<Value>(
        _ operation: (InferenceConnectionService, PlatformAdministrationAccess) async throws -> Value
    ) async throws -> Value {
        let context = try AuthContext.requireCurrent()
        guard inferenceConnections?.platformAdminRole != nil else { throw ServerError.forbidden }
        return try await inferenceOperation(platform: true) { runtime in
            let access = try await runtime.service.preparePlatformCredentialAccess(context: context)
            return try await operation(runtime.service, access)
        }
    }

    func listPlatformInferenceCredentials(
        _ input: Operations.ListPlatformInferenceCredentials.Input
    ) async throws -> Operations.ListPlatformInferenceCredentials.Output {
        try await platformCredentialOperation { service, access in
            let page = try Self.credentialPage(after: input.query.afterId, limit: input.query.limit)
            let rows = try await service.listPlatformCredentials(page: page, access: access)
            return .ok(.init(headers: .init(cacheControl: .noStore), body: .json(try rows.map(Self.platformCredentialMetadata))))
        }
    }

    func registerPlatformInferenceCredential(
        _ input: Operations.RegisterPlatformInferenceCredential.Input
    ) async throws -> Operations.RegisterPlatformInferenceCredential.Output {
        try await platformCredentialOperation { service, access in
            guard case .json(let body) = input.body else { throw ServerError.jsonBodyRequired }
            try await service.changePlatformCredential(
                .register(id: Self.inferenceID(input.path.credentialId), label: body.label),
                route: Self.reviewedCredentialRoute(body.route),
                access: access
            )
            return .noContent(.init(headers: .init(cacheControl: .noStore)))
        }
    }

    func rotatePlatformInferenceCredential(
        _ input: Operations.RotatePlatformInferenceCredential.Input
    ) async throws -> Operations.RotatePlatformInferenceCredential.Output {
        try await platformCredentialOperation { service, access in
            guard case .json(let body) = input.body else { throw ServerError.jsonBodyRequired }
            let request = try InferenceConnectionService.PlatformCredentialRotationRequest(
                route: Self.reviewedCredentialRoute(body.route),
                credentialID: Self.inferenceID(input.path.credentialId),
                versionID: Self.inferenceID(input.path.versionId),
                expectedVersionID: body.expectedVersionId.map(Self.inferenceID)
            )
            _ = try await service.rotatePlatformCredential(request, credential: Data(body.credential.utf8), access: access)
            return .noContent(.init(headers: .init(cacheControl: .noStore)))
        }
    }

    func activateConfirmedPlatformInferenceCredential(
        _ input: Operations.ActivateConfirmedPlatformInferenceCredential.Input
    ) async throws -> Operations.ActivateConfirmedPlatformInferenceCredential.Output {
        try await platformCredentialOperation { service, access in
            guard case .json(let body) = input.body else { throw ServerError.jsonBodyRequired }
            try await service.activateConfirmedPlatformCredential(.init(
                route: Self.reviewedCredentialRoute(body.route),
                credentialID: Self.inferenceID(input.path.credentialId),
                versionID: Self.inferenceID(input.path.versionId),
                expectedVersionID: body.expectedVersionId.map(Self.inferenceID)
            ), access: access)
            return .noContent(.init(headers: .init(cacheControl: .noStore)))
        }
    }

    func revokePlatformInferenceCredential(
        _ input: Operations.RevokePlatformInferenceCredential.Input
    ) async throws -> Operations.RevokePlatformInferenceCredential.Output {
        try await platformCredentialOperation { service, access in
            guard case .json(let body) = input.body else { throw ServerError.jsonBodyRequired }
            try await service.changePlatformCredential(
                .revoke(id: Self.inferenceID(input.path.credentialId), expected: .init(
                    active: body.expectedActiveVersionId.map(Self.inferenceID),
                    pending: body.expectedPendingVersionId.map(Self.inferenceID)
                )),
                route: Self.reviewedCredentialRoute(body.route),
                access: access
            )
            return .noContent(.init(headers: .init(cacheControl: .noStore)))
        }
    }

    func listPlatformInferenceCredentialAssignments(
        _ input: Operations.ListPlatformInferenceCredentialAssignments.Input
    ) async throws -> Operations.ListPlatformInferenceCredentialAssignments.Output {
        try await platformCredentialOperation { service, access in
            let page = try Self.credentialPage(after: input.query.afterId, limit: input.query.limit)
            let rows = try await service.listPlatformAssignments(
                credentialID: Self.inferenceID(input.path.credentialId), page: page, access: access
            )
            let assignments = rows.map {
                Components.Schemas.PlatformInferenceCredentialAssignmentMetadata(id: $0.id.uuidString, groupId: $0.groupID.uuidString)
            }
            return .ok(.init(headers: .init(cacheControl: .noStore), body: .json(assignments)))
        }
    }

    func setPlatformInferenceCredentialAssignment(
        _ input: Operations.SetPlatformInferenceCredentialAssignment.Input
    ) async throws -> Operations.SetPlatformInferenceCredentialAssignment.Output {
        try await platformCredentialOperation { service, access in
            guard case .json(let body) = input.body else { throw ServerError.jsonBodyRequired }
            let assignment = try IntegrationCredentialRepository.Assignment(
                id: Self.inferenceID(input.path.assignmentId),
                credentialID: Self.inferenceID(input.path.credentialId),
                groupID: Self.inferenceID(body.groupId)
            )
            try await service.changePlatformCredential(
                body.active ? .assign(assignment) : .revokeAssignment(assignment),
                route: Self.reviewedCredentialRoute(body.route),
                access: access
            )
            return .noContent(.init(headers: .init(cacheControl: .noStore)))
        }
    }
}
