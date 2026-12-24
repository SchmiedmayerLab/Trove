// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import HTTPTypes
import OpenAPIRuntime
import TroveAPIServer


/// Bounds the bodies that no earlier middleware has read. The transport streams bodies without a limit, and
/// generated decoding collects a JSON body completely before it checks any schema bound.
struct RequestBodyLimitMiddleware: ServerMiddleware {
    static let limit = 1024 * 1024
    static let consentPDFBytes = 10_000_000
    /// JSON encoders may escape every slash of the Base64 drawings, which doubles their size.
    static let consentSignatureBytes =
        2 * ConsentResponseRequirements.maximumSignatures * ConsentResponseRequirements.maximumSignatureLength
    /// A consent submission carries its PDF next to its JSON parts, which generated decoding collects without a limit.
    /// The largest document and all signatures fit next to the other parts, which share the default limit.
    static let consentBytes = consentPDFBytes + consentSignatureBytes + limit

    /// These operations read their stream under their own limits.
    private static let streamed: Set<String> = [
        Operations.UploadParticipantRecordingTransfer.id,
        Operations.CompleteParticipantTask.id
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
        let bounded: HTTPBody
        do {
            if operationID == Operations.PostParticipantEnrollmentsEnrollmentIdConsents.id {
                bounded = try BoundedRequestBody.limit(body, to: Self.consentBytes)
            } else {
                bounded = HTTPBody(try await BoundedRequestBody.collect(body, upTo: Self.limit))
            }
        } catch BoundedRequestBody.ReadError.tooLarge {
            throw ServerError.requestTooLarge
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            throw ServerError.invalidRequestBody
        }
        return try await next(request, bounded, metadata)
    }
}
