//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import GroveFHIRContract
import HTTPTypes
import OpenAPIRuntime
import TroveAPIServer


/// The generated optional fields treat JSON null as omission. Validate presence before forwarding
/// the original bytes to the generated decoder, which still owns value decoding.
private struct ExportScopePresence: Decodable {
    private enum CodingKeys: String, CodingKey { case scope }

    private struct Scope: Decodable {
        private enum CodingKeys: String, CodingKey, CaseIterable {
            case measurementTypes, start, end, subjectIds
        }

        init(from decoder: any Decoder) throws {
            let scope = try decoder.container(keyedBy: CodingKeys.self)
            for key in CodingKeys.allCases where scope.contains(key) {
                if try scope.decodeNil(forKey: key) { throw ServerError.invalidRequestBody }
            }
            _ = try scope.decodeIfPresent([Selector].self, forKey: .measurementTypes)
        }
    }

    private struct Selector: Decodable {
        private enum CodingKeys: String, CodingKey { case sourceTypeIdentifier }

        init(from decoder: any Decoder) throws {
            let selector = try decoder.container(keyedBy: CodingKeys.self)
            if selector.contains(.sourceTypeIdentifier) {
                _ = try selector.decode(String.self, forKey: .sourceTypeIdentifier)
            }
        }
    }

    init(from decoder: any Decoder) throws {
        let request = try decoder.container(keyedBy: CodingKeys.self)
        if request.contains(.scope) {
            _ = try request.decode(Scope.self, forKey: .scope)
        }
    }
}


/// Check presence without decoding the Bundle or its record commitments a second time.
private struct RecordBundleCompressionPresence: Decodable {
    private enum CodingKeys: String, CodingKey { case bundleCompression }

    init(from decoder: any Decoder) throws {
        let request = try decoder.container(keyedBy: CodingKeys.self)
        if request.contains(.bundleCompression), try request.decodeNil(forKey: .bundleCompression) {
            throw ServerError.invalidRequestBody
        }
    }
}


/// Bound ingestion envelopes and scenario requests before generated JSON decoding; authentication runs first.
struct ClinicalRequestBodyMiddleware: ServerMiddleware {
    static let scenarioBytes = 4 * 1024 * 1024
    private static let exportBytes = 2 * 1024 * 1024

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
        case Operations.CreateStudyExport.id:
            return try await next(request, exportBody(body), metadata)
        case Operations.StartTaskSession.id: limit = 4096
        case Operations.DeclareParticipantRecordingTransfer.id:
            limit = RecordingTransferDeclaration.maximumBytes
        case Operations.SubmitParticipantRecordBundle.id:
            return try await next(request, recordBundleBody(request, body: body), metadata)
        case Operations.PostParticipantSourcesSourceIdEvents.id, Operations.SubmitParticipantEventBatch.id:
            limit = limits.envelopeBytes
        case Operations.LookupParticipantEventReceipt.id, Operations.AttributeParticipantEvent.id: limit = 1024 * 1024
        case Operations.EvaluateQuestionnaireScenarios.id, Operations.PreviewQuestionnaireObservations.id:
            // Researcher draft access is authorized by the operation itself.
            limit = Self.scenarioBytes
            participantOnly = false
        default:
            return try await next(request, body, metadata)
        }
        return try await next(request, boundedBody(body, limit: limit, participantOnly: participantOnly), metadata)
    }

    private func boundedBody(_ body: HTTPBody?, limit: Int, participantOnly: Bool) async throws -> HTTPBody {
        if participantOnly {
            _ = try AuthContext.checkIsParticipant()
        }
        return HTTPBody(try await collect(body, upTo: limit, participantOnly: participantOnly))
    }

    private func recordBundleBody(_ request: HTTPRequest, body: HTTPBody?) async throws -> HTTPBody {
        _ = try AuthContext.checkIsParticipant()
        guard request.headerFields[.contentEncoding] == nil else {
            throw ServerError.badRequest("Packed Bundle submission does not use HTTP Content-Encoding")
        }
        let bytes = try await collect(body, upTo: limits.envelopeBytes, participantOnly: true)
        do {
            // A duplicate or escaped alias must not hide an explicit null from the generated decoder.
            try StrictJSONDocument.validate(bytes, rejectCanonicalAliases: true)
            try Task.checkCancellation()
            _ = try JSONDecoder().decode(RecordBundleCompressionPresence.self, from: bytes)
            try Task.checkCancellation()
        } catch {
            try Task.checkCancellation()
            throw ServerError.invalidRequestBody
        }
        return HTTPBody(bytes)
    }

    private func authoringBody(_ body: HTTPBody?, operationID: String) async throws -> HTTPBody {
        let context = try AuthContext.requireCurrent()
        guard context.roles.contains(context.researcherRole) else { throw ServerError.forbidden }
        // Leave room for a base64 document envelope or a proposal with citations and scenarios.
        let limit = operationID == Operations.CreateAuthoringJob.id ? 352 * 1024 : 2 * 1024 * 1024
        return HTTPBody(try await collect(body, upTo: limit, participantOnly: false))
    }

    private func exportBody(_ body: HTTPBody?) async throws -> HTTPBody {
        _ = try AuthContext.checkIsResearcher()
        let bytes = try await collect(body, upTo: Self.exportBytes, participantOnly: false)
        do {
            _ = try JSONDecoder().decode(ExportScopePresence.self, from: bytes)
        } catch {
            throw ServerError.invalidRequestBody
        }
        return HTTPBody(bytes)
    }

    private func collect(_ body: HTTPBody?, upTo limit: Int, participantOnly: Bool) async throws -> Data {
        guard let body else { throw ServerError.invalidRequestBody }
        do {
            return try await BoundedRequestBody.collect(body, upTo: limit)
        } catch BoundedRequestBody.ReadError.tooLarge {
            throw ServerError(
                status: .contentTooLarge,
                title: "Request Too Large",
                detail: participantOnly ? "Clinical request exceeds its supported size" : "The request exceeds its supported size"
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
