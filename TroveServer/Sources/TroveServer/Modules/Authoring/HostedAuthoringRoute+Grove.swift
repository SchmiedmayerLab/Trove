// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import AsyncHTTPClient
import Foundation
import GroveLLM
import GroveLLMOpenAI


/// Own the Grove queue for the lifetime of one request.
final class HostedGroveSession: LLMGenerationSession {
    private let session: LLMOpenAISession
    private let queue: Task<Void, Never>

    @MainActor var state: LLMState {
        get { session.state }
        set { session.state = newValue }
    }

    @MainActor var context: LLMContext {
        get { session.context }
        set { session.context = newValue }
    }

    init(platform: LLMOpenAIPlatform, schema: LLMOpenAISchema) {
        session = platform(with: schema)
        queue = Task { await platform.run() }
    }

    func generate() async throws -> AsyncThrowingStream<String, any Error> {
        try await session.generate()
    }

    func generateEvents() async throws -> AsyncThrowingStream<LLMGenerationEvent, any Error> {
        try await session.generateEvents()
    }

    func cancel() {
        session.cancel()
        queue.cancel()
    }

    deinit {
        queue.cancel()
    }
}


extension HostedAuthoringRoute {
    struct GroveEndpoint: Sendable {
        let url: URL
        let model: String

        func checkSession(
            credential: Data,
            outputTokens: Int,
            maximumWireBytes: Int,
            client: HTTPClient,
            authorize: @escaping HostedAuthoringDispatchGate.Authorization
        ) throws -> InferenceConnectionCheck.Session {
            let gate = checkDispatchGate(maximumWireBytes: maximumWireBytes, authorize: authorize)
            let session = try makeSession(credential: credential, outputTokens: outputTokens, gate: gate, client: client)
            return .init(session, gate: gate, terminalUsage: { $0.terminalUsage })
        }

        func checkDispatchGate(maximumWireBytes: Int, authorize: @escaping HostedAuthoringDispatchGate.Authorization) -> HostedAuthoringDispatchGate {
            HostedAuthoringDispatchGate(
                endpoint: url,
                operation: .responses,
                maximumBodyBytes: maximumWireBytes,
                deadline: .now + .seconds(InferenceConnectionCheck.timeoutSeconds),
                validateBody: HostedAuthoringWireRequest.validateCheckStorage,
                authorize: authorize
            )
        }

        func makeSession(
            credential: Data, outputTokens: Int, gate: HostedAuthoringDispatchGate, client: HTTPClient
        ) throws -> any LLMGenerationSession {
            guard let token = String(data: credential, encoding: .utf8) else {
                throw InferenceConnectionService.Failure.unavailable
            }
            let platform = LLMOpenAIPlatform(configuration: .init(
                serverUrl: url,
                authToken: .constant(token),
                apiMode: .fixed(.responses),
                streamingFallback: false,
                responseStorage: .disabled,
                concurrentStreams: 1,
                retryPolicy: .never,
                middlewares: [gate],
                transport: HostedAuthoringTransport(client: client, gate: gate)
            ))
            let schema = LLMOpenAISchema(
                parameters: .init(modelType: .init(rawValue: model), modelAccessTest: false),
                modelParameters: .init(maxOutputLength: outputTokens)
            )
            return HostedGroveSession(platform: platform, schema: schema)
        }
    }

    /// Construct a fresh Responses-only platform for each authorized request.
    static func grove(
        destination: GroveEndpoint, budget: HostedAuthoringInference.Budget, maximumWireBytes: Int, timeout: Duration, client: HTTPClient
    ) -> Self {
        Self(
            endpoint: destination.url,
            model: destination.model,
            budget: budget,
            maximumWireBytes: maximumWireBytes,
            timeout: timeout
        ) { credential, outputTokens, gate in
            try destination.makeSession(credential: credential, outputTokens: outputTokens, gate: gate, client: client)
        }
    }
}
