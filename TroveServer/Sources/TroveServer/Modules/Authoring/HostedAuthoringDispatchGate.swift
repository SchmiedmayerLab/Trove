// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import HTTPTypes
import OpenAPIRuntime
import Synchronization


/// The last middleware on a fresh, single-operation Grove inference session.
struct HostedAuthoringDispatchGate: ClientMiddleware {
    typealias Handoff = @Sendable () async throws -> Void
    typealias Authorization = @Sendable (@escaping Handoff) async throws -> Void

    enum Operation: String, Sendable {
        case responses = "createResponse"
        case chatCompletions = "createChatCompletion"

        var path: String {
            switch self {
            case .responses: "/responses"
            case .chatCompletions: "/chat/completions"
            }
        }
    }

    enum Evidence: Equatable, Sendable {
        case notForwarded
        case possiblySent
    }

    enum Refusal: Error, Equatable {
        case unavailable
    }

    private final class State: Sendable {
        private enum Stage { case ready, preparing, forwarded, closed }
        private let stage = Mutex(Stage.ready)

        func prepare() throws {
            try stage.withLock {
                guard $0 == .ready else { throw Refusal.unavailable }
                $0 = .preparing
            }
        }

        func forward(by deadline: ContinuousClock.Instant, start: @Sendable () throws -> Void) throws {
            try stage.withLock {
                try Task.checkCancellation()
                guard $0 == .preparing, ContinuousClock.now < deadline else { throw Refusal.unavailable }
                try start()
                $0 = .forwarded
            }
        }

        func close() -> Evidence {
            stage.withLock {
                if $0 == .forwarded {
                    return .possiblySent
                }
                $0 = .closed
                return .notForwarded
            }
        }
    }

    let endpoint: URL
    let operation: Operation
    let maximumBodyBytes: Int
    let deadline: ContinuousClock.Instant
    let validateBody: @Sendable (Data) throws -> Void
    private let authorize: Authorization
    private let state = State()

    init(
        endpoint: URL,
        operation: Operation,
        maximumBodyBytes: Int,
        deadline: ContinuousClock.Instant,
        validateBody: @escaping @Sendable (Data) throws -> Void = { _ in },
        authorize: @escaping Authorization
    ) {
        self.endpoint = endpoint
        self.operation = operation
        self.maximumBodyBytes = maximumBodyBytes
        self.deadline = deadline
        self.validateBody = validateBody
        self.authorize = authorize
    }

    func matches(_ request: HTTPRequest, baseURL: URL, operationID: String) -> Bool {
        request.method == .post && operationID == operation.rawValue && request.path == operation.path
            && baseURL.absoluteString.utf8.elementsEqual(endpoint.absoluteString.utf8)
    }

    func intercept(
        _ request: HTTPRequest,
        body: HTTPBody?,
        baseURL: URL,
        operationID: String,
        next: @Sendable (HTTPRequest, HTTPBody?, URL) async throws -> (HTTPResponse, HTTPBody?)
    ) async throws -> (HTTPResponse, HTTPBody?) {
        guard matches(request, baseURL: baseURL, operationID: operationID),
              maximumBodyBytes > 0, ContinuousClock.now < deadline, let body else { throw Refusal.unavailable }
        try state.prepare()
        let bytes: Data
        do {
            bytes = try await BoundedRequestBody.collect(body, upTo: maximumBodyBytes)
            guard !bytes.isEmpty, ContinuousClock.now < deadline else { throw Refusal.unavailable }
            try validateBody(bytes)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw Refusal.unavailable
        }

        return try await next(request, HTTPBody(bytes), endpoint)
    }

    /// The authorization transaction stays open through the synchronous transport handoff.
    func forward(_ start: @escaping @Sendable () throws -> Void) async throws {
        try await withTaskCancellationHandler {
            do {
                try await authorize {
                    try state.forward(by: deadline, start: start)
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try Task.checkCancellation()
                throw Refusal.unavailable
            }
        } onCancel: {
            cancelHandoff()
        }
    }

    func cancelHandoff() {
        _ = state.close()
    }

    /// Close before releasing a reservation for a locally confirmed non-send.
    func close() async -> Evidence {
        state.close()
    }
}
