//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import HTTPTypes
import Logging
import OpenAPIRuntime
import TroveAPIServer


struct ErrorMiddleware: ServerMiddleware {
    let logger: Logger

    func intercept(
        _ request: HTTPRequest,
        body: HTTPBody?,
        metadata: ServerRequestMetadata,
        operationID: String,
        next: (HTTPRequest, HTTPBody?, ServerRequestMetadata) async throws -> (HTTPResponse, HTTPBody?)
    ) async throws -> (HTTPResponse, HTTPBody?) {
        do {
            return try await next(request, body, metadata)
        } catch {
            var response = problemResponse(for: error, operationID: operationID)
            // Browser download control responses are private and transient.
            if StudyExportBrowserForm.operations.contains(operationID)
                || StudyExportBrowserForm.controlOperations.contains(operationID) {
                response.0.headerFields[.cacheControl] = "no-store"
            }
            return response
        }
    }

    private func problemResponse(for error: any Error, operationID: String) -> (HTTPResponse, HTTPBody?) {
        let underlying = (error as? OpenAPIRuntime.ServerError)?.underlyingError ?? error
        // Error values and decoding contexts can contain submitted clinical data,
        // credentials, SQL bindings, or paths. Only static type names are diagnostic.
        let diagnostics: Logger.Metadata = [
            "operationID": .string(operationID),
            "errorType": .string(String(reflecting: type(of: underlying)))
        ]
        if let serverError = underlying as? ServerError {
            if serverError.status.code >= 500 {
                // Titles are static and name the problem type; details and diagnostics stay in the server.
                let metadata = diagnostics.merging(["title": .string(serverError.title)]) { $1 }
                if ServerError.isClockDeferral(serverError) {
                    logger.notice("Server operation deferred", metadata: metadata)
                } else {
                    logger.error("Server operation failed", metadata: metadata)
                }
                return ServerError(
                    status: serverError.status,
                    title: serverError.title,
                    detail: "An unexpected error occurred",
                    clockWait: serverError.clockWait
                ).httpResponse
            }
            return serverError.httpResponse
        }
        if let busy = ServerError.busy(for: underlying) {
            // An export can hold a lock for long. Used up connections can also mean an outage.
            logger.log(level: ServerError.isLockTimeout(underlying) ? .notice : .error, "Server operation deferred", metadata: diagnostics)
            return busy.httpResponse
        }
        if underlying is DecodingError {
            logger.info("Invalid request body", metadata: diagnostics)
            return ServerError.invalidRequestBody.httpResponse
        }
        if let conversionError = underlying as? any HTTPResponseConvertible,
           (400..<500).contains(conversionError.httpStatus.code) {
            // Preserve the runtime's request-error classification, never its
            // description, response body or headers, which may contain input.
            logger.info("Invalid request", metadata: diagnostics)
            return ServerError(
                status: conversionError.httpStatus,
                title: "Invalid Request",
                detail: "The request could not be decoded"
            ).httpResponse
        }
        logger.critical("Unexpected server error", metadata: diagnostics)
        return ServerError.unexpectedError.httpResponse
    }
}
