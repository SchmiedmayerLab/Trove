// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import AsyncHTTPClient
import Foundation
import HTTPTypes
import NIOCore
import NIOHTTP1
import OpenAPIRuntime
import Synchronization
import Vapor


/// Sends the gate's authorized replay once and buffers the response through end of body.
struct HostedAuthoringTransport: ClientTransport {
    private struct ClientLifecycle: LifecycleHandler {
        let client: HTTPClient

        func shutdownAsync(_ app: Application) async {
            do {
                try await client.shutdown()
            } catch {
                app.logger.error("Hosted inference client shutdown failed")
            }
        }
    }

    private final class PendingExchange: Sendable {
        let task = Mutex<HostedAuthoringHTTPExchange?>(nil)
    }

    let client: HTTPClient
    let gate: HostedAuthoringDispatchGate

    static func makeClient(application: Application) throws -> HTTPClient {
        let policy = try application.outboundTransport
        var configuration = HTTPClient.Configuration(
            tlsConfiguration: policy.tls, redirectConfiguration: .disallow, decompression: .disabled
        )
        configuration.connectionPool.retryConnectionEstablishment = false
        configuration.tracing.tracer = nil
        let client = HTTPClient(eventLoopGroup: application.eventLoopGroup, configuration: configuration)
        application.lifecycle.use(ClientLifecycle(client: client))
        return client
    }

    func send(
        _ request: HTTPRequest, body: HTTPBody?, baseURL: URL, operationID: String
    ) async throws -> (HTTPResponse, HTTPBody?) {
        let endpoint = gate.endpoint
        guard gate.matches(request, baseURL: baseURL, operationID: operationID),
              endpoint.scheme == "https", endpoint.host != nil, endpoint.user == nil, endpoint.password == nil,
              endpoint.query == nil, endpoint.fragment == nil,
              gate.maximumBodyBytes > 0, ContinuousClock.now < gate.deadline, let body else {
            throw HostedAuthoringDispatchGate.Refusal.unavailable
        }
        let bytes = try await BoundedRequestBody.collect(body, upTo: gate.maximumBodyBytes)
        var headers = HTTPHeaders()
        // AHC derives the authority and framing from the configured URL and replay bytes.
        for header in request.headerFields where [.accept, .authorization, .contentType].contains(header.name) {
            headers.add(name: header.name.canonicalName, value: header.value)
        }
        headers.add(name: "Accept-Encoding", value: "identity")
        let outbound = try HTTPClient.Request(
            url: endpoint.absoluteString + gate.operation.path, method: .POST, headers: headers, body: .byteBuffer(ByteBuffer(bytes: bytes))
        )
        let response = try await execute(outbound)
        guard response.headers["content-encoding"].allSatisfy({
            $0.trimmingCharacters(in: .whitespaces).caseInsensitiveCompare("identity") == .orderedSame
        }) else { throw HostedAuthoringDispatchGate.Refusal.unavailable }
        var fields = HTTPFields()
        for header in response.headers {
            if let name = HTTPField.Name(header.name) {
                fields.append(HTTPField(name: name, value: header.value))
            }
        }
        let collected = response.body.map { Data($0.readableBytesView) } ?? Data()
        return (.init(status: .init(code: Int(response.status.code)), headerFields: fields), HTTPBody(collected))
    }

    private func execute(_ request: HTTPClient.Request) async throws -> HTTPClient.Response {
        let exchange = PendingExchange()
        return try await withTaskCancellationHandler {
            try await submit(request, exchange: exchange)
        } onCancel: {
            gate.cancelHandoff()
            exchange.task.withLock { $0?.cancel() }
        }
    }

    private func submit(
        _ request: HTTPClient.Request, exchange: PendingExchange
    ) async throws -> HTTPClient.Response {
        do {
            try await gate.forward {
                let start = NIODeadline.now()
                let remaining = ContinuousClock.now.duration(to: gate.deadline).components
                let nanoseconds = remaining.seconds * 1_000_000_000 + remaining.attoseconds / 1_000_000_000
                guard nanoseconds > 0 else { throw HTTPClientError.deadlineExceeded }
                exchange.task.withLock {
                    $0 = HostedAuthoringHTTPExchange.start(
                        request: request, client: client, deadline: start + .nanoseconds(nanoseconds), maximumResponseBytes: gate.maximumBodyBytes
                    )
                }
            }
        } catch {
            exchange.task.withLock { $0?.cancel() }
            throw error
        }
        guard let submitted = exchange.task.withLock({ $0 }) else { throw HostedAuthoringDispatchGate.Refusal.unavailable }
        let response = try await submitted.response()
        try Task.checkCancellation()
        guard ContinuousClock.now < gate.deadline else { throw HTTPClientError.deadlineExceeded }
        return response
    }
}
