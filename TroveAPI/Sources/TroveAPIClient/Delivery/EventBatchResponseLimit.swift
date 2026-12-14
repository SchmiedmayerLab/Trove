// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import HTTPTypes
import OpenAPIRuntime
import TroveAPITypes


/// Bounds batch response bytes before the generated client decodes them.
public struct EventBatchResponseLimit: ClientMiddleware {
    static let maximumBytes = 256 * 1024

    public init() {}

    public func intercept(
        _ request: HTTPRequest,
        body: HTTPBody?,
        baseURL: URL,
        operationID: String,
        next: (HTTPRequest, HTTPBody?, URL) async throws -> (HTTPResponse, HTTPBody?)
    ) async throws -> (HTTPResponse, HTTPBody?) {
        let (response, responseBody) = try await next(request, body, baseURL)
        guard operationID == Operations.SubmitParticipantEventBatch.id || operationID == Operations.SubmitParticipantRecordBundle.id,
              let responseBody else {
            return (response, responseBody)
        }
        let bytes = try await Data(collecting: responseBody, upTo: Self.maximumBytes)
        return (response, HTTPBody(bytes))
    }
}
