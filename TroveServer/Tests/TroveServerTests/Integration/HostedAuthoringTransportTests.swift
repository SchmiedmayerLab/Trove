// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import AsyncHTTPClient
import Foundation
import HTTPTypes
import NIOCore
import OpenAPIRuntime
import Synchronization
import Testing
@testable import TroveServer
import Vapor


struct HostedAuthoringTransportTests {
    private final class StalledProvider: AsyncMiddleware {
        let requests = Mutex(0)
        let holdingBody = Mutex(false)
        let prefix = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()

        func respond(to request: Request, chainingTo next: any AsyncResponder) async throws -> Response {
            requests.withLock { $0 += 1 }
            return try await next.respond(to: request)
        }

        func configure(_ app: Application, excess: Int, headerDelay: Duration) {
            app.middleware.use(self)
            app.post("v1", "responses") { _ in
                try await Task.sleep(for: headerDelay)
                return Response(body: .init(managedAsyncStream: { writer in
                    self.holdingBody.withLock { $0 = true }
                    defer { self.holdingBody.withLock { $0 = false } }
                    try await writer.write(.buffer(ByteBuffer(repeating: 97, count: HostedAuthoringTransportTests.limit + excess)))
                    self.prefix.continuation.yield(())
                    self.prefix.continuation.finish()
                    for await _ in self.release.stream {}
                }))
            }
        }

        func stop() {
            prefix.continuation.finish()
            release.continuation.finish()
        }
    }

    private static let limit = 16_384

    private static func send(
        client: HTTPClient, endpoint: URL, timeout: Duration
    ) async throws -> (HTTPResponse, HTTPBody?) {
        let gate = HostedAuthoringDispatchGate(
            endpoint: endpoint, operation: .responses, maximumBodyBytes: Self.limit, deadline: .now + timeout, authorize: { try await $0() }
        )
        let transport = HostedAuthoringTransport(client: client, gate: gate)
        var request = HTTPRequest(method: .post, scheme: nil, authority: nil, path: "/responses")
        request.headerFields[.authorization] = "Bearer fixture-credential"
        request.headerFields[.acceptEncoding] = "gzip"
        return try await gate.intercept(
            request, body: HTTPBody(Data("{}".utf8)), baseURL: endpoint, operationID: "createResponse"
        ) { request, body, baseURL in
            try await transport.send(request, body: body, baseURL: baseURL, operationID: "createResponse")
        }
    }

    private static func withStalledProvider(
        excess: Int = 0,
        headerDelay: Duration = .zero,
        test: (HTTPClient, URL, StalledProvider) async throws -> Void
    ) async throws {
        let provider = StalledProvider()
        try await HostedAuthoringLoopback.withProvider(configure: { app in
            provider.configure(app, excess: excess, headerDelay: headerDelay)
        }) { app, endpoint, policy in
            // Release the fixture when the client returns, with a backstop for a broken client.
            let backstop = Task {
                try await Task.sleep(for: .seconds(8))
                provider.stop()
            }
            defer {
                backstop.cancel()
                provider.stop()
            }
            policy.configure(app)
            let client = try HostedAuthoringTransport.makeClient(application: app)
            try await test(client, endpoint, provider)
            #expect(provider.requests.withLock { $0 } == 1)
        }
    }

    @Test(arguments: [200, 307, 503], [0, 1])
    func chunkedResponsesAreBoundedAtEveryStatus(status: Int, excess: Int) async throws {
        let sends = Mutex(0)
        try await HostedAuthoringLoopback.withProvider(configure: { app in
            app.post("v1", "responses") { request in
                sends.withLock { $0 += 1 }
                #expect(request.headers.first(name: "Accept-Encoding") == "identity")
                #expect(request.headers.bearerAuthorization?.token == "fixture-credential")
                let body = Response.Body(managedAsyncStream: { writer in
                    for size in [Self.limit / 2, Self.limit / 2, excess] where size > 0 {
                        try await writer.write(.buffer(ByteBuffer(repeating: 97, count: size)))
                    }
                })
                return Response(status: .init(statusCode: status), headers: ["Location": "/target"], body: body)
            }
            app.on(.POST, "target") { _ in
                Issue.record("Hosted transport followed a redirect")
                return Response(status: .ok)
            }
        }) { app, endpoint, policy in
            policy.configure(app)
            let client = try HostedAuthoringTransport.makeClient(application: app)
            if excess == 0 {
                let (response, body) = try await Self.send(client: client, endpoint: endpoint, timeout: .seconds(10))
                #expect(response.status.code == status)
                #expect(response.headerFields[.transferEncoding] == "chunked")
                let data = try await BoundedRequestBody.collect(#require(body), upTo: Self.limit)
                #expect(data == Data(repeating: 97, count: Self.limit))
            } else {
                await #expect(throws: ResponseAccumulator.ResponseTooBigError.self) {
                    _ = try await Self.send(client: client, endpoint: endpoint, timeout: .seconds(10))
                }
            }
            #expect(sends.withLock { $0 } == 1)
        }
    }

    @Test
    func stalledBodyUsesTheDeadlineFromBeforeResponseHeaders() async throws {
        try await Self.withStalledProvider(headerDelay: .milliseconds(1_500)) { client, endpoint, provider in
            let timeout = Duration.seconds(3)
            let started = ContinuousClock.now
            await #expect(throws: HTTPClientError.deadlineExceeded) {
                _ = try await Self.send(client: client, endpoint: endpoint, timeout: timeout)
            }
            let elapsed = started.duration(to: .now)
            #expect(elapsed >= timeout)
            #expect(elapsed < .seconds(4))
            var written = provider.prefix.stream.makeAsyncIterator()
            #expect(await written.next() != nil)
            #expect(provider.holdingBody.withLock { $0 })
        }
    }

    @Test
    func stalledBodyStopsPromptlyWhenCallerCancels() async throws {
        try await Self.withStalledProvider { client, endpoint, provider in
            let request = Task { try await Self.send(client: client, endpoint: endpoint, timeout: .seconds(10)) }
            defer { request.cancel() }
            var written = provider.prefix.stream.makeAsyncIterator()
            try #require(await written.next() != nil)
            try #require(provider.holdingBody.withLock { $0 })
            let cancelled = ContinuousClock.now
            request.cancel()
            await #expect(throws: CancellationError.self) {
                _ = try await request.value
            }
            #expect(cancelled.duration(to: .now) < .seconds(2))
            #expect(provider.holdingBody.withLock { $0 })
        }
    }

    @Test
    func stalledOversizedBodyFailsBeforeTheProviderClosesIt() async throws {
        try await Self.withStalledProvider(excess: 1) { client, endpoint, provider in
            await #expect(throws: ResponseAccumulator.ResponseTooBigError.self) {
                _ = try await Self.send(client: client, endpoint: endpoint, timeout: .seconds(3))
            }
            #expect(provider.holdingBody.withLock { $0 })
        }
    }

    @Test
    func realConnectionCheckUsesTheBoundedTransport() async throws {
        let sends = Mutex(0)
        try await HostedAuthoringLoopback.withProvider(configure: { app in
            app.post("v1", "responses") { request in
                sends.withLock { $0 += 1 }
                #expect(request.headers.first(name: "Accept-Encoding") == "identity")
                #expect(request.headers.bearerAuthorization?.token == "fixture-credential")
                let body = try #require(request.body.data)
                try HostedAuthoringWireRequest.validateCheckStorage(Data(buffer: body))
                #expect(String(decoding: body.readableBytesView, as: UTF8.self).contains("Reply with exactly OK."))
                return HostedAuthoringLoopback.checkResponse()
            }
        }) { app, endpoint, policy in
            policy.configure(app)
            let client = try HostedAuthoringTransport.makeClient(application: app)
            let destination = HostedAuthoringRoute.GroveEndpoint(url: endpoint, model: "fixture-model")
            let check = InferenceConnectionCheck { outputTokens in
                try destination.checkSession(
                    credential: Data("fixture-credential".utf8),
                    outputTokens: outputTokens,
                    maximumWireBytes: Self.limit,
                    client: client,
                    authorize: { try await $0() }
                )
            }
            #expect(await check.run() == .finished(.passed, input: 16, output: 1))
            #expect(sends.withLock { $0 } == 1)
        }
    }
}
