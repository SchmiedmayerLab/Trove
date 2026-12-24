// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import AsyncHTTPClient
import NIOCore


/// Submits an authorized request synchronously and lets the caller await it after releasing the authorization lock.
struct HostedAuthoringHTTPExchange: Sendable {
    private let task: HTTPClient.Task<HTTPClient.Response>

    /// `maximumResponseBytes` must be nonnegative and fit in a NIO `ByteBuffer`.
    static func start(
        request: HTTPClient.Request,
        client: HTTPClient,
        deadline: NIODeadline,
        maximumResponseBytes: Int
    ) -> Self {
        // The delegate rejects an oversized chunk before appending it. Its task completes at end of body.
        let delegate = ResponseAccumulator(request: request, maxBodySize: maximumResponseBytes)
        return Self(task: client.execute(request: request, delegate: delegate, deadline: deadline))
    }

    func response() async throws -> HTTPClient.Response {
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            let response: HTTPClient.Response
            do {
                response = try await task.futureResult.get()
            } catch {
                try Task.checkCancellation()
                throw error
            }
            try Task.checkCancellation()
            return response
        } onCancel: {
            cancel()
        }
    }

    func cancel() {
        task.cancel()
    }
}
