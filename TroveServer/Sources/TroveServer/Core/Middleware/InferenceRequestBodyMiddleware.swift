// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import HTTPTypes
import OpenAPIRuntime
import TroveAPIServer


/// Bound credential and policy envelopes before generated decoding and enforce bodyless operations.
struct InferenceRequestBodyMiddleware: ServerMiddleware {
    private struct CredentialSelectionEnvelope: Decodable {
        enum CodingKeys: String, CodingKey, CaseIterable {
            case expectedSelectionId, platformAssignmentId, platformVersionId
        }

        let hasExplicitNull: Bool

        init(from decoder: any Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            hasExplicitNull = try CodingKeys.allCases.contains { try fields.contains($0) && fields.decodeNil(forKey: $0) }
        }
    }

    private struct FirstUseEnvelope: Decodable {
        enum CodingKeys: String, CodingKey {
            case defaultGrant
        }

        init(from decoder: any Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            if try fields.contains(.defaultGrant) && fields.decodeNil(forKey: .defaultGrant) {
                throw ServerError.invalidRequestBody
            }
            _ = try Components.Schemas.InferenceConnectionFirstUseInput(from: decoder)
        }
    }

    static func platformCredentialLimit(for operationID: String) -> Int? {
        switch operationID {
        case Operations.RotatePlatformInferenceCredential.id:
            32 * 1024
        case Operations.RegisterPlatformInferenceCredential.id, Operations.ActivateConfirmedPlatformInferenceCredential.id,
             Operations.RevokePlatformInferenceCredential.id, Operations.SetPlatformInferenceCredentialAssignment.id:
            4096
        case Operations.ListPlatformInferenceCredentials.id, Operations.ListPlatformInferenceCredentialAssignments.id:
            0
        default:
            nil
        }
    }

    static func teamCredentialSettingsLimit(for operationID: String) -> Int? {
        switch operationID {
        case Operations.GetInferenceConnectionCredentialSelection.id:
            0
        case Operations.SelectInferenceConnectionCredential.id, Operations.EstablishInferenceConnection.id:
            4096
        default:
            nil
        }
    }

    private static func limit(for operationID: String) -> Int? {
        switch operationID {
        case Operations.CreateInferenceConnection.id, Operations.RotateInferenceConnectionCredential.id:
            // Leave room for the maximum credential to be encoded with JSON escapes.
            32 * 1024
        case Operations.CreateHostedAuthoringCandidate.id, Operations.SetPlatformInferenceDefaultRoute.id,
             Operations.SetPlatformInferenceDefaultEligibility.id:
            4096
        case Operations.ApproveInferenceConnectionPolicy.id:
            128 * 1024
        case Operations.CheckInferenceConnection.id, Operations.DisableInferenceConnection.id,
             Operations.RevokeInferenceConnectionPolicyApproval.id:
            0
        default:
            nil
        }
    }

    func intercept(
        _ request: HTTPRequest,
        body: HTTPBody?,
        metadata: ServerRequestMetadata,
        operationID: String,
        next: (HTTPRequest, HTTPBody?, ServerRequestMetadata) async throws -> (HTTPResponse, HTTPBody?)
    ) async throws -> (HTTPResponse, HTTPBody?) {
        let platformCredentialLimit = Self.platformCredentialLimit(for: operationID)
        guard let limit = platformCredentialLimit ?? Self.teamCredentialSettingsLimit(for: operationID) ?? Self.limit(for: operationID) else {
            return try await next(request, body, metadata)
        }
        if platformCredentialLimit != nil || operationID == Operations.SetPlatformInferenceDefaultRoute.id
            || operationID == Operations.SetPlatformInferenceDefaultEligibility.id {
            _ = try AuthContext.requireCurrent()
        } else {
            // Team operations; an account without a membership is refused before its body is read.
            guard try AuthContext.checkIsResearcher().isTeamMember else { throw ServerError.forbidden }
        }
        guard let body else {
            guard limit == 0 else { throw ServerError.invalidRequestBody }
            return try await next(request, nil, metadata)
        }
        let bounded: HTTPBody?
        do {
            let bytes = try await BoundedRequestBody.collect(body, upTo: limit)
            // Inspect presence before the generated decoder treats null as omission.
            if operationID == Operations.SelectInferenceConnectionCredential.id,
               let envelope = try? JSONDecoder().decode(CredentialSelectionEnvelope.self, from: bytes), envelope.hasExplicitNull {
                throw ServerError.invalidRequestBody
            }
            if operationID == Operations.EstablishInferenceConnection.id {
                _ = try InferenceJSON.decode(FirstUseEnvelope.self, from: bytes)
            }
            bounded = limit == 0 ? nil : HTTPBody(bytes)
        } catch BoundedRequestBody.ReadError.tooLarge {
            throw ServerError(status: .contentTooLarge, title: "Request Too Large", detail: "The request exceeds its supported size")
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            throw ServerError.invalidRequestBody
        }
        return try await next(request, bounded, metadata)
    }
}
