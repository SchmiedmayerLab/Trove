// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import TroveAPIServer


struct InferenceConnectionHTTPRuntime: Sendable {
    let service: InferenceConnectionService
    let authentication: CredentialEncryption?

    /// The platform administrator role of the authorization service, the only source of the role.
    var platformAdminRole: String? {
        service.authorization.platformAdminRole
    }

    init(service: InferenceConnectionService, authentication: CredentialEncryption?) {
        self.service = service
        self.authentication = authentication
    }
}


extension Controller {
    static func inferenceID(_ value: String) throws -> UUID {
        // Foundation can parse through the first NUL. Require the exact wire identity.
        guard value.utf8.count == 36, value.utf8.allSatisfy({ $0 < 0x80 }),
              let id = UUID(uuidString: value), value.uppercased().utf8.elementsEqual(id.uuidString.utf8) else {
            throw ServerError.badRequest("Invalid inference identifier")
        }
        return id
    }

    private static func approvalResponse(_ approval: InferenceConnectionService.PolicyApproval) -> Components.Schemas.InferencePolicyApproval {
        .init(
            approvalId: approval.id.uuidString,
            purpose: .questionnaireAuthoring,
            routeGeneration: String(approval.routeGeneration),
            routeRevision: approval.routeRevision,
            evidenceSHA256: approval.evidenceSHA256,
            validFrom: approval.validFrom,
            validUntil: approval.validUntil
        )
    }

    private static func metadataResponse(_ response: InferenceConnectionService.Metadata) -> Components.Schemas.InferenceConnectionMetadata {
        let status: Components.Schemas.InferenceConnectionMetadata.StatusPayload = switch response.status {
        case .ready: .active
        case .disabled: .disabled
        case .awaitingCredential, .awaitingApproval, .unavailable: .inactive
        }
        return .init(
            connectionId: response.id.uuidString,
            routeId: response.routeID,
            label: response.label,
            status: status,
            credentialVersion: response.credentialRevision?.uuidString,
            last4: response.lastFour,
            routeGeneration: response.routeGeneration.map(String.init),
            routeRevision: response.routeRevision,
            evidenceSHA256: response.evidenceSHA256,
            approval: response.approval.map(approvalResponse)
        )
    }

    private static func writeResponse(_ response: InferenceConnectionService.Metadata) throws -> Components.Schemas.InferenceCredentialWriteReceipt {
        guard let revision = response.credentialRevision else { throw ServerError.unexpectedError }
        return .init(value1: metadataResponse(response), value2: .init(credentialVersion: revision.uuidString))
    }

    func inferenceOperation<Value>(
        platform: Bool = false, _ operation: (InferenceConnectionHTTPRuntime) async throws -> Value
    ) async throws -> Value {
        let unavailable = ServerError(status: .serviceUnavailable, title: "Inference Unavailable", detail: "Inference connection is unavailable")
        guard let inferenceConnections, platform || inferenceConnections.authentication != nil else { throw unavailable }
        do {
            return try await operation(inferenceConnections)
        } catch let error as ServerError {
            throw error
        } catch InferenceCredentialCommandStore.Failure.keyReused {
            throw ServerError.conflict("This idempotency key was used with different content")
        } catch InferenceConnectionService.Failure.checkRateLimited {
            throw ServerError(status: .tooManyRequests, title: "Inference Check Rate Limited", detail: "Try the check later")
        } catch InferenceConnectionService.Failure.policyChanged {
            throw ServerError.conflict("The registered route policy has changed")
        } catch InferenceConnectionService.Failure.approvalAlreadyPresent {
            throw ServerError.conflict("An unexpired policy approval already exists")
        } catch ManagedInferenceCredentialStore.Failure.invalidCredential {
            throw ServerError.badRequest("Unsupported credential format")
        } catch InferenceConnectionService.Failure.invalidLabel {
            throw ServerError.badRequest("Unsupported connection label")
        } catch InferenceConnectionService.Failure.invalidPrincipalScope {
            throw ServerError.badRequest("Unsupported approval principal scope")
        } catch {
            // Managed providers and SQL drivers can include request details in error descriptions.
            throw unavailable
        }
    }

    func createInferenceConnection(_ input: Operations.CreateInferenceConnection.Input) async throws -> Operations.CreateInferenceConnection.Output {
        guard case .json(let body) = input.body else { throw ServerError.jsonBodyRequired }
        return try await inferenceOperation { runtime in
            guard let authentication = runtime.authentication else { throw InferenceConnectionService.Failure.unavailable }
            let groupID = try Self.inferenceID(input.path.groupId)
            let defaultGrant = try Self.connectionDefaultGrant(body.defaultGrant, groupID: groupID)
            let receipt = try await runtime.service.writeCredential(
                groupID: groupID,
                target: .create(routeID: body.routeId, label: body.label, defaultGrant: defaultGrant),
                credential: Data(body.credential.utf8),
                requestID: Self.inferenceID(input.headers.idempotencyKey),
                authentication: authentication
            )
            return .created(.init(headers: .init(cacheControl: .noStore), body: .json(try Self.writeResponse(receipt))))
        }
    }

    func establishInferenceConnection(
        _ input: Operations.EstablishInferenceConnection.Input
    ) async throws -> Operations.EstablishInferenceConnection.Output {
        guard case .json(let body) = input.body else { throw ServerError.jsonBodyRequired }
        guard let generation = Int64(body.routeGeneration), generation > 0, String(generation) == body.routeGeneration,
              (1...120).contains(body.routeId.utf8.count), body.evidenceSHA256.utf8.count == 64,
              body.evidenceSHA256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            throw ServerError.badRequest("Invalid route evidence")
        }
        return try await inferenceOperation { runtime in
            let groupID = try Self.inferenceID(input.path.groupId)
            let receipt = try await runtime.service.create(.init(
                groupID: groupID,
                connectionID: Self.inferenceID(input.path.connectionId),
                route: .init(id: body.routeId, generation: generation, evidenceSHA256: body.evidenceSHA256),
                label: body.label,
                defaultGrant: Self.connectionDefaultGrant(body.defaultGrant, groupID: groupID)
            ))
            return .created(.init(headers: .init(cacheControl: .noStore), body: .json(Self.metadataResponse(receipt))))
        }
    }

    func getInferenceConnection(_ input: Operations.GetInferenceConnection.Input) async throws -> Operations.GetInferenceConnection.Output {
        try await inferenceOperation { runtime in
            do {
                let metadata = try await runtime.service.metadata(
                    groupID: Self.inferenceID(input.path.groupId), connectionID: Self.inferenceID(input.path.connectionId)
                )
                return .ok(.init(headers: .init(cacheControl: .noStore), body: .json(Self.metadataResponse(metadata))))
            } catch InferenceConnectionService.Failure.unavailable {
                throw ServerError.notFound("Inference connection not found")
            }
        }
    }

    func rotateInferenceConnectionCredential(
        _ input: Operations.RotateInferenceConnectionCredential.Input
    ) async throws -> Operations.RotateInferenceConnectionCredential.Output {
        guard case .json(let body) = input.body else { throw ServerError.jsonBodyRequired }
        return try await inferenceOperation { runtime in
            guard let authentication = runtime.authentication else { throw InferenceConnectionService.Failure.unavailable }
            let receipt = try await runtime.service.writeCredential(
                groupID: Self.inferenceID(input.path.groupId),
                target: .rotate(connectionID: Self.inferenceID(input.path.connectionId)),
                credential: Data(body.credential.utf8),
                requestID: Self.inferenceID(input.headers.idempotencyKey),
                authentication: authentication
            )
            return .ok(.init(headers: .init(cacheControl: .noStore), body: .json(try Self.writeResponse(receipt))))
        }
    }

    func disableInferenceConnection(
        _ input: Operations.DisableInferenceConnection.Input
    ) async throws -> Operations.DisableInferenceConnection.Output {
        try await inferenceOperation { runtime in
            try await runtime.service.disable(groupID: Self.inferenceID(input.path.groupId), connectionID: Self.inferenceID(input.path.connectionId))
            return .noContent(.init(headers: .init(cacheControl: .noStore)))
        }
    }

    func approveInferenceConnectionPolicy(
        _ input: Operations.ApproveInferenceConnectionPolicy.Input
    ) async throws -> Operations.ApproveInferenceConnectionPolicy.Output {
        guard case .json(let body) = input.body else { throw ServerError.jsonBodyRequired }
        guard let generation = Int64(body.routeGeneration), generation > 0, String(generation) == body.routeGeneration else {
            throw ServerError.badRequest("Unsupported route generation")
        }
        return try await inferenceOperation { runtime in
            let result = try await runtime.service.approvePolicy(
                groupID: Self.inferenceID(input.path.groupId),
                connectionID: Self.inferenceID(input.path.connectionId),
                request: .init(
                    routeGeneration: generation,
                    routeRevision: body.routeRevision,
                    evidenceSHA256: body.evidenceSHA256,
                    validUntil: body.validUntil,
                    allowedActors: body.allowedPrincipals.map { .init(issuer: $0.issuer, subject: $0.subject) }
                )
            )
            return .created(.init(headers: .init(cacheControl: .noStore), body: .json(Self.approvalResponse(result))))
        }
    }

    func revokeInferenceConnectionPolicyApproval(
        _ input: Operations.RevokeInferenceConnectionPolicyApproval.Input
    ) async throws -> Operations.RevokeInferenceConnectionPolicyApproval.Output {
        try await inferenceOperation { runtime in
            try await runtime.service.revokePolicy(
                groupID: Self.inferenceID(input.path.groupId),
                connectionID: Self.inferenceID(input.path.connectionId),
                approvalID: Self.inferenceID(input.path.approvalId)
            )
            return .noContent(.init(headers: .init(cacheControl: .noStore)))
        }
    }

    func checkInferenceConnection(_ input: Operations.CheckInferenceConnection.Input) async throws -> Operations.CheckInferenceConnection.Output {
        try await inferenceOperation { runtime in
            let outcome = try await runtime.service.check(
                groupID: Self.inferenceID(input.path.groupId), connectionID: Self.inferenceID(input.path.connectionId)
            )
            return .ok(.init(headers: .init(cacheControl: .noStore), body: .json(.init(outcome: outcome == .passed ? .passed : .failed))))
        }
    }

    func createHostedAuthoringCandidate(
        _ input: Operations.CreateHostedAuthoringCandidate.Input
    ) async throws -> Operations.CreateHostedAuthoringCandidate.Output {
        guard case .json(let body) = input.body else { throw ServerError.jsonBodyRequired }
        let target = try StudyService.HostedAuthoringTarget(
            studyID: Self.inferenceID(input.path.studyId),
            jobID: Self.inferenceID(input.path.jobId),
            requestID: Self.inferenceID(body.requestId),
            baseRevision: DraftRevision.parse(ifMatch: input.headers.ifMatch),
            componentID: Self.inferenceID(body.componentId)
        )
        let connection = try Self.inferenceID(body.connectionId)
        return try await inferenceOperation { runtime in
            do {
                let job = try await studyService.reviewHostedAuthoringProposal(target, connectionID: connection, connections: runtime.service)
                return .ok(.init(headers: .init(cacheControl: .noStore), body: .json(job)))
            } catch HostedAuthoringUsage.Failure.exhausted {
                throw ServerError(
                    status: .tooManyRequests, title: "Inference Allowance Exhausted", detail: "The approved inference allowance is exhausted"
                )
            }
        }
    }
}
