//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import HTTPTypes
import OpenAPIRuntime
import TroveAPIServer


/// Bound ingestion envelopes and scenario requests before generated JSON decoding; authentication runs first.
struct ClinicalRequestBodyMiddleware: ServerMiddleware {
    static let scenarioBytes = 4 * 1024 * 1024
    /// Holds the 128 entries a submission may carry. The app keeps the reasons of one entry within 22,000 bytes.
    static let omissionBytes = 8 * 1024 * 1024
    private static let participantLimits = [
        Operations.StartTaskSession.id: 4096,
        Operations.DeclareParticipantRecordingTransfer.id: RecordingTransferDeclaration.maximumBytes,
        Operations.SubmitParticipantOmissions.id: omissionBytes,
        Operations.LookupParticipantEventReceipt.id: 1024 * 1024,
        Operations.AttributeParticipantEvent.id: 1024 * 1024
    ]

    var limits: EventSubmissionLimits.Configuration = .standard

    func intercept(
        _ request: HTTPRequest,
        body: HTTPBody?,
        metadata: ServerRequestMetadata,
        operationID: String,
        next: (HTTPRequest, HTTPBody?, ServerRequestMetadata) async throws -> (HTTPResponse, HTTPBody?)
    ) async throws -> (HTTPResponse, HTTPBody?) {
        let limit: Int
        var participantOnly = true
        switch operationID {
        case Operations.CreateAuthoringJob.id, Operations.CreateAuthoringCandidate.id:
            return try await next(request, authoringBody(body, operationID: operationID), metadata)
        case Operations.UploadParticipantRecordingTransfer.id:
            return try await next(request, recordingBody(request, body: body), metadata)
        case Operations.PostParticipantSourcesSourceIdEvents.id, Operations.SubmitParticipantEventBatch.id,
             Operations.SubmitParticipantRecordBundle.id:
            limit = limits.envelopeBytes
        case Operations.EvaluateQuestionnaireScenarios.id:
            // Researcher draft access is authorized by the operation itself.
            limit = Self.scenarioBytes
            participantOnly = false
        default:
            guard let participantLimit = Self.participantLimits[operationID] else {
                return try await next(request, body, metadata)
            }
            limit = participantLimit
        }
        if participantOnly {
            _ = try AuthContext.checkIsParticipant()
        }
        let bytes = try await collect(body, upTo: limit, participantOnly: participantOnly)
        return try await next(request, HTTPBody(bytes), metadata)
    }

    private func authoringBody(_ body: HTTPBody?, operationID: String) async throws -> HTTPBody {
        let context = try AuthContext.requireCurrent()
        guard context.roles.contains(context.researcherRole) else { throw ServerError.forbidden }
        // Leave room for a base64 document envelope or a proposal with citations and scenarios.
        let limit = operationID == Operations.CreateAuthoringJob.id ? 352 * 1024 : 2 * 1024 * 1024
        return HTTPBody(try await collect(body, upTo: limit, participantOnly: false))
    }

    private func collect(_ body: HTTPBody?, upTo limit: Int, participantOnly: Bool) async throws -> Data {
        guard let body else { throw ServerError.invalidRequestBody }
        do {
            return try await BoundedRequestBody.collect(body, upTo: limit)
        } catch BoundedRequestBody.ReadError.tooLarge {
            guard participantOnly else { throw ServerError.requestTooLarge }
            throw ServerError(
                status: .contentTooLarge, title: "Request Too Large", detail: "Clinical request exceeds its supported size"
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            throw ServerError(status: .serviceUnavailable, title: "Upload Interrupted", detail: "Retry the unchanged request")
        }
    }

    /// Preserve streaming while checking transport metadata before any byte can reach storage.
    private func recordingBody(_ request: HTTPRequest, body: HTTPBody?) throws -> HTTPBody {
        _ = try AuthContext.checkIsParticipant()
        guard let body, request.headerFields[.contentEncoding] == nil,
              let rawLength = request.headerFields[.contentLength], !rawLength.isEmpty,
              rawLength.utf8.allSatisfy({ (48...57).contains($0) }), let length = Int64(rawLength),
              (1...Int64(Int32.max)).contains(length) else {
            throw ServerError.badRequest("Recording upload requires Content-Length and no HTTP Content-Encoding")
        }
        return HTTPBody(body, length: .known(length), iterationBehavior: body.iterationBehavior)
    }
}
