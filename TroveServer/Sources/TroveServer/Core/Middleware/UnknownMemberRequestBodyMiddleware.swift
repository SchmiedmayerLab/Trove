// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import HTTPTypes
import OpenAPIRuntime
import TroveAPIServer
import TroveAPITypes


/// Rejects unknown members in request bodies whose schema maps to hand-written content types.
///
/// The generated decoding of these bodies rejects unknown members of generated schemas but cannot mark the request,
/// so the hand-written content types (study details, consent, informational and questionnaire content) tolerate them
/// there, as they do in stored rows and responses. This middleware decodes the exact body once more with
/// `CodingUserInfoKey.rejectsUnknownMembers` set before the generated decoding runs.
struct UnknownMemberRequestBodyMiddleware: ServerMiddleware {
    /// A questionnaire may reach the validator's limit; JSON escaping can double its size inside the request.
    static let limit = 2 * FHIRValidationClient.maximumBytes

    static func schema(for operationID: String) -> (any Decodable.Type)? {
        switch operationID {
        case Operations.PatchStudiesStudyId.id:
            Components.Schemas.StudyPatchInput.self
        case Operations.PostStudiesStudyIdComponentsInformational.id, Operations.PutStudiesStudyIdComponentsInformationalComponentId.id:
            Components.Schemas.InformationalComponentInput.self
        case Operations.PostStudiesStudyIdComponentsQuestionnaire.id, Operations.PutStudiesStudyIdComponentsQuestionnaireComponentId.id:
            Components.Schemas.QuestionnaireComponentInput.self
        case Operations.CreateAuthoringCandidate.id:
            Components.Schemas.AuthoringCandidateInput.self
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
        guard let schema = Self.schema(for: operationID), let body else {
            return try await next(request, body, metadata)
        }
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
            _ = try decoder.decode(schema, from: bytes)
        } catch {
            throw ServerError.invalidRequestBody
        }
        return try await next(request, HTTPBody(bytes), metadata)
    }
}
