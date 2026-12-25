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


/// An error that directly models an RFC 7807 Problem Details response.
struct ServerError: Error, Sendable {
    static let jsonBodyRequired = badRequest("Request body must be JSON")
    static let invalidRequestBody = badRequest("Invalid request body format")
    static let requestTooLarge = Self(
        status: .contentTooLarge, title: "Request Too Large", detail: "The request exceeds its supported size"
    )
    static let missingToken = unauthorized("Missing Authorization header")
    static let invalidToken = unauthorized("Invalid or expired token")
    static let forbidden = Self(status: .forbidden, title: "Forbidden", detail: "Insufficient permissions")
    static let unexpectedError = internalServerError("An unexpected error occurred")
    /// A stored provider registration violates its invariants and needs an operator to configure it again.
    static let providerRegistrationUnreadable = internalServerError(
        "A stored provider registration cannot be read; an operator must configure it again",
        title: "Provider Registration Unreadable"
    )
    static let enrollmentWithdrawn = conflict("The participant has withdrawn from the study")
    /// Another session of the task occurrence was confirmed first; the device keeps its own response as not accepted.
    static let taskSessionSuperseded = Self(
        status: .conflict,
        title: "Task Session Superseded",
        detail: "Another session of this task was accepted first; this session's outcome is not accepted"
    )
    /// The device distinguishes these two from any other 404 or 412 before it removes an answer that was never accepted.
    static let taskReceiptNotFound = Self(status: .notFound, title: "Task Receipt Not Found", detail: "The session has no accepted outcome")
    static let taskSessionNotConfirmed = Self(
        status: .init(code: 412), title: "Task Session Not Confirmed", detail: "The session of the task was not confirmed"
    )
    static let endpointNotImplemented = Self(status: .notImplemented, title: "Not Implemented", detail: "Endpoint not implemented")

    let status: HTTPResponse.Status
    /// A static name of the problem type, never built from request or stored data: server error responses and their
    /// log entries include it while they withhold the detail.
    let title: String
    let detail: String
    /// Findings in the form draft validation reports them; empty for most problems.
    let diagnostics: [ValidationDiagnostic]

    let eventClosure: String?
    let transferClosure: String?
    /// Set only by ``deferred(until:asOf:title:detail:)``: whole seconds until the request can succeed.
    let clockWait: Int?

    init(
        status: HTTPResponse.Status,
        title: String,
        detail: String,
        diagnostics: [ValidationDiagnostic] = [],
        eventClosure: String? = nil,
        transferClosure: String? = nil,
        clockWait: Int? = nil
    ) {
        self.status = status
        self.title = title
        self.detail = detail
        self.diagnostics = diagnostics
        self.eventClosure = eventClosure
        self.transferClosure = transferClosure
        self.clockWait = clockWait
    }

    static func badRequest(_ detail: String) -> Self {
        Self(status: .badRequest, title: "Bad Request", detail: detail)
    }

    static func unauthorized(_ detail: String) -> Self {
        Self(status: .unauthorized, title: "Unauthorized", detail: detail)
    }

    static func forbidden(_ detail: String) -> Self {
        Self(status: .forbidden, title: "Forbidden", detail: detail)
    }

    static func notFound(_ detail: String) -> Self {
        Self(status: .notFound, title: "Not Found", detail: detail)
    }

    static func notFound(resource: String, identifier: String) -> Self {
        .notFound("\(resource) with identifier '\(identifier)' was not found")
    }

    static func conflict(_ detail: String) -> Self {
        Self(status: .conflict, title: "Conflict", detail: detail)
    }

    static func preconditionFailed(_ detail: String) -> Self {
        Self(status: .init(code: 412), title: "Precondition Failed", detail: detail)
    }

    static func conflict(resource: String, identifier: String) -> Self {
        .conflict("\(resource) with identifier '\(identifier)' already exists")
    }

    /// Refuses a request until this server's clock reaches a recorded time or the end of a lease. The same request succeeds or is refused then.
    static func deferred(until time: Date, asOf: Date, title: String, detail: String) -> Self {
        let seconds = Int(exactly: time.timeIntervalSince(asOf).rounded(.up)) ?? 1
        return Self(status: .serviceUnavailable, title: title, detail: detail, clockWait: max(1, seconds))
    }

    static func isClockDeferral(_ error: any Error) -> Bool {
        (error as? Self)?.clockWait != nil
    }

    static func internalServerError(_ detail: String, title: String = "Internal Server Error") -> Self {
        Self(status: .internalServerError, title: title, detail: detail)
    }
}

extension ServerError {
    var httpResponse: (HTTPResponse, HTTPBody?) {
        let problemDetails = Components.Schemas.ProblemDetails(
            title: title,
            status: status.code,
            detail: detail,
            diagnostics: diagnostics.isEmpty ? nil : diagnostics,
            eventClosure: eventClosure,
            transferClosure: transferClosure
        )

        var headerFields = HTTPFields()
        headerFields[.contentType] = "application/problem+json; charset=utf-8"
        headerFields[.cacheControl] = "no-store"
        if let clockWait {
            headerFields[.retryAfter] = String(clockWait)
        }

        let body: HTTPBody?
        if let data = try? JSONEncoder().encode(problemDetails) {
            body = HTTPBody(data)
        } else {
            body = nil
        }

        return (HTTPResponse(status: status, headerFields: headerFields), body)
    }
}
