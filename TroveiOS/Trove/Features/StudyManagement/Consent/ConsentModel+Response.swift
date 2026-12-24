//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import HTTPTypes
import OpenAPIRuntime
import TroveAPIClient


extension ConsentModel {
    nonisolated static func record(
        from output: Operations.PostParticipantEnrollmentsEnrollmentIdConsents.Output
    ) throws -> Components.Schemas.ConsentRecordResponse {
        switch output {
        case .created(let response): return try response.body.json
        case .preconditionFailed(let response):
            guard try response.body.applicationProblemJson.status == 412 else { throw ConsentFailure.outcomeUnknown }
            throw ConsentFailure.reviewRequired
        case .unauthorized: throw ConsentFailure.signInRequired
        case .forbidden(let response): throw try denial(403, response.body.applicationProblemJson)
        case .notFound(let response): throw try denial(404, response.body.applicationProblemJson)
        case .badRequest, .conflict: throw ConsentFailure.refused
        // A deferred consent was not recorded. The exact retry sends the retained submission again.
        case .serviceUnavailable: throw ConsentFailure.outcomeUnknown
        case .contentTooLarge: throw ConsentFailure.submissionTooLarge
        case let .undocumented(status, payload): throw failure(status: status, payload)
        }
    }

    nonisolated static func records(
        from output: Operations.GetParticipantEnrollmentsEnrollmentIdConsents.Output
    ) throws -> [Components.Schemas.ConsentRecordResponse] {
        switch output {
        case .ok(let response): return try response.body.json
        case .unauthorized: throw ConsentFailure.signInRequired
        case .forbidden(let response): throw try denial(403, response.body.applicationProblemJson)
        case .notFound(let response): throw try denial(404, response.body.applicationProblemJson)
        case let .undocumented(status, payload): throw failure(status: status, payload)
        }
    }

    /// Only the server's own problem answer is final. A gateway can answer with the same status, but it does not know the
    /// submission. Its answer has no problem body, which the generated client reports as an error, or names another status.
    nonisolated private static func denial(_ status: Int, _ problem: Components.Schemas.ProblemDetails) -> ConsentFailure {
        problem.status == status ? .accessDenied : .outcomeUnknown
    }

    /// Every client error that the server reports, except a timeout and a rate limit, is final. Any other answer leaves the
    /// outcome open.
    nonisolated private static func failure(status: Int, _ payload: UndocumentedPayload) -> ConsentFailure {
        let isProblem = payload.headerFields[.contentType]?.lowercased().hasPrefix("application/problem+json") == true
        return isProblem && (400..<500).contains(status) && ![408, 429].contains(status) ? .refused : .outcomeUnknown
    }
}
