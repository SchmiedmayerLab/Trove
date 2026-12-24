// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import HTTPTypes
import OpenAPIRuntime
import TroveAPIServer
import TroveAPITypes


/// Rejects unknown members in request bodies whose schemas are also read from storage or returned in responses.
///
/// Generated decoding rejects unknown members of every schema with `additionalProperties: false`, wherever it runs, so
/// the contract keeps that keyword only on schemas that appear in request bodies alone. The schemas shared with stored
/// rows and responses (hand-written content types, the health data component content and the authoring proposal)
/// tolerate unknown members by default. This middleware decodes the exact body with shapes for those schemas and
/// `CodingUserInfoKey.rejectsUnknownMembers` set before the generated decoding runs.
struct UnknownMemberRequestBodyMiddleware: ServerMiddleware {
    /// A questionnaire may reach the validator's limit; JSON escaping can double its size inside the request.
    static let limit = 2 * FHIRValidationClient.maximumBytes

    static func shapes(for operationID: String) -> [any Decodable.Type] {
        switch operationID {
        case Operations.PatchStudiesStudyId.id:
            [Components.Schemas.StudyPatchInput.self]
        case Operations.PostStudiesStudyIdComponentsInformational.id, Operations.PutStudiesStudyIdComponentsInformationalComponentId.id:
            [Components.Schemas.InformationalComponentInput.self]
        case Operations.PostStudiesStudyIdComponentsQuestionnaire.id, Operations.PutStudiesStudyIdComponentsQuestionnaireComponentId.id:
            [AuthoringProposalShape.Instrument.self]
        case Operations.PostStudiesStudyIdComponentsHealthData.id, Operations.PutStudiesStudyIdComponentsHealthDataComponentId.id:
            [HealthDataComponentShape.self]
        case Operations.CreateAuthoringCandidate.id:
            [AuthoringProposalShape.self]
        default:
            []
        }
    }

    func intercept(
        _ request: HTTPRequest,
        body: HTTPBody?,
        metadata: ServerRequestMetadata,
        operationID: String,
        next: (HTTPRequest, HTTPBody?, ServerRequestMetadata) async throws -> (HTTPResponse, HTTPBody?)
    ) async throws -> (HTTPResponse, HTTPBody?) {
        let shapes = Self.shapes(for: operationID)
        guard !shapes.isEmpty, let body else {
            return try await next(request, body, metadata)
        }
        // Only researchers, directly or through a delegated draft editor, reach these operations; refuse others
        // before buffering their body.
        let context = try AuthContext.requireCurrent()
        guard context.roles.contains(context.researcherRole) else { throw ServerError.forbidden }
        let bytes: Data
        do {
            bytes = try await BoundedRequestBody.collect(body, upTo: Self.limit)
        } catch BoundedRequestBody.ReadError.tooLarge {
            throw ServerError(status: .contentTooLarge, title: "Request Too Large", detail: "The request exceeds its supported size")
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            throw ServerError.invalidRequestBody
        }
        let decoder = JSONDecoder()
        decoder.userInfo[.rejectsUnknownMembers] = true
        let transcoder = Configuration.trove.dateTranscoder
        decoder.dateDecodingStrategy = .custom { decoder in
            try transcoder.decode(try decoder.singleValueContainer().decode(String.self))
        }
        do {
            for shape in shapes {
                _ = try decoder.decode(shape, from: bytes)
            }
        } catch {
            throw ServerError.invalidRequestBody
        }
        return try await next(request, HTTPBody(bytes), metadata)
    }
}
