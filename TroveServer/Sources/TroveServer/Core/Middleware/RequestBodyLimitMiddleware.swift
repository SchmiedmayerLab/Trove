// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import HTTPTypes
import OpenAPIRuntime
import TroveAPIServer


/// Bounds the JSON bodies that no earlier middleware has read. The transport streams bodies without a limit, and
/// generated decoding collects a JSON body completely before it checks any schema bound.
struct RequestBodyLimitMiddleware: ServerMiddleware {
    static let limit = 1024 * 1024

    /// These operations read their stream under their own limits.
    private static let streamed: Set<String> = [
        Operations.UploadParticipantRecordingTransfer.id,
        Operations.CompleteParticipantTask.id,
        Operations.PostParticipantEnrollmentsEnrollmentIdConsents.id
    ]

    func intercept(
        _ request: HTTPRequest,
        body: HTTPBody?,
        metadata: ServerRequestMetadata,
        operationID: String,
        next: (HTTPRequest, HTTPBody?, ServerRequestMetadata) async throws -> (HTTPResponse, HTTPBody?)
    ) async throws -> (HTTPResponse, HTTPBody?) {
        // Only the connection's own body is single-use; an earlier middleware passes on the bytes it bounded.
        guard let body, body.iterationBehavior == .single, !Self.streamed.contains(operationID) else {
            return try await next(request, body, metadata)
        }
        _ = try AuthContext.requireCurrent()
        let bytes: Data
        do {
            bytes = try await BoundedRequestBody.collect(body, upTo: Self.limit)
        } catch BoundedRequestBody.ReadError.tooLarge {
            throw ServerError(status: .contentTooLarge, title: "Request Too Large", detail: "The request exceeds its supported size")
        } catch BoundedRequestBody.ReadError.lengthMismatch {
            throw ServerError.invalidRequestBody
        }
        return try await next(request, HTTPBody(bytes), metadata)
    }
}
