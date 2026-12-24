// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import HTTPTypes
import OpenAPIRuntime
import TroveAPIServer


/// Wraps authentication and request decoding so credential failures carry the same cache policy as successes.
struct InferenceCredentialCacheMiddleware: ServerMiddleware {
    private static func isPlatformDefaultOperation(_ operationID: String) -> Bool {
        switch operationID {
        case Operations.ListPlatformInferenceRoutes.id, Operations.SetPlatformInferenceDefaultRoute.id,
             Operations.ListPlatformInferenceDefaultTeams.id, Operations.SetPlatformInferenceDefaultEligibility.id:
            true
        default:
            false
        }
    }

    func intercept(
        _ request: HTTPRequest,
        body: HTTPBody?,
        metadata: ServerRequestMetadata,
        operationID: String,
        next: (HTTPRequest, HTTPBody?, ServerRequestMetadata) async throws -> (HTTPResponse, HTTPBody?)
    ) async throws -> (HTTPResponse, HTTPBody?) {
        let (response, responseBody) = try await next(request, body, metadata)
        guard InferenceRequestBodyMiddleware.platformCredentialLimit(for: operationID) != nil
                || InferenceRequestBodyMiddleware.teamCredentialSettingsLimit(for: operationID) != nil
                || Self.isPlatformDefaultOperation(operationID) else {
            return (response, responseBody)
        }
        var uncached = response
        uncached.headerFields[.cacheControl] = "no-store"
        return (uncached, responseBody)
    }
}
