// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import AsyncHTTPClient
import Foundation
import NIOCore
import NIOHTTP1
import SotoSecretsManager
import Synchronization
import Testing
@testable import TroveServer
import Vapor


struct CertificatePublisherHTTPTransportTests {
    @Test
    func dedicatedTransportRejectsRedirectsAndWrongDestinations() throws {
        let hosts: Set<String> = ["sts.us-west-2.amazonaws.com", "secretsmanager.us-west-2.amazonaws.com"]
        for host in hosts {
            let url = try #require(URL(string: "https://\(host)/"))
            try CertificatePublisherHTTPTransport.validate(request: .init(url: url, method: .POST, headers: [:], body: .init()), hosts: hosts)
        }
        for address in [
            "http://sts.us-west-2.amazonaws.com/", "https://sts.us-west-2.amazonaws.com.evil.example/",
            "https://sts.us-west-2.amazonaws.com/redirect", "https://secretsmanager.us-west-2.amazonaws.com/?x=1",
            "https://sts.us-west-2.amazonaws.com:443/", "https://secretsmanager.us-west-2.amazonaws.com/%2F"
        ] {
            let url = try #require(URL(string: address))
            let request = AWSHTTPRequest(url: url, method: .POST, headers: [:], body: .init())
            #expect(throws: CertificatePublisher.Failure.self) { try CertificatePublisherHTTPTransport.validate(request: request, hosts: hosts) }
        }
        for status in [HTTPResponseStatus.movedPermanently, .found, .seeOther, .temporaryRedirect, .permanentRedirect] {
            #expect(throws: CertificatePublisher.Failure.refusedRedirect) {
                try CertificatePublisherHTTPTransport.validate(status: status)
            }
        }
        try CertificatePublisherHTTPTransport.validate(status: .ok)
    }

    @Test
    func rejectsOversizedBufferedBodyBeforeSubmission() async throws {
        let host = "sts.us-west-2.amazonaws.com"
        let url = try #require(URL(string: "https://\(host)/"))
        let limit = CertificatePublisherHTTPTransport.maximumBodyBytes
        let exact = AWSHTTPRequest(url: url, method: .POST, headers: [:], body: .init(buffer: ByteBuffer(repeating: 0, count: limit)))
        _ = try await CertificatePublisherHTTPTransport.prepare(request: exact, hosts: [host])
        let oversized = AWSHTTPRequest(
            url: url,
            method: .POST,
            headers: [:],
            body: .init(buffer: ByteBuffer(repeating: 0, count: limit + 1))
        )
        await #expect(throws: CertificatePublisher.Failure.requestTooLarge) {
            _ = try await CertificatePublisherHTTPTransport.prepare(request: oversized, hosts: [host])
        }
    }

    @Test
    func rejectsStreamingBodyWithoutConsumingProducer() async throws {
        let host = "secretsmanager.us-west-2.amazonaws.com"
        let url = try #require(URL(string: "https://\(host)/"))
        let iterations = Mutex(0)
        for length: Int? in [nil, 0, 1] {
            let stream = AsyncStream<ByteBuffer>(unfolding: {
                iterations.withLock { $0 += 1 }
                return nil
            })
            let request = AWSHTTPRequest(
                url: url, method: .POST, headers: [:], body: .init(asyncSequence: stream, length: length)
            )
            await #expect(throws: CertificatePublisher.Failure.streamingRequest) {
                _ = try await CertificatePublisherHTTPTransport.prepare(request: request, hosts: [host])
            }
        }
        #expect(iterations.withLock { $0 } == 0)
    }

    @Test
    func clientDoesNotForwardPostBodyOnRedirect() async throws {
        // Exercise the exact production client configuration against an isolated loopback listener.
        let redirects = Mutex(0)
        let app = try await Application.make(.testing)
        let client = HTTPClient(configuration: CertificatePublisherHTTPTransport.configuration)
        app.post("original") { request in
            request.redirect(to: "/redirect-target", redirectType: .temporary)
        }
        app.post("redirect-target") { _ in
            redirects.withLock { $0 += 1 }
            return HTTPStatus.ok
        }
        do {
            try await app.server.start(address: .hostname("127.0.0.1", port: 0))
            let port = try #require(app.http.server.shared.localAddress?.port)
            let request = try HTTPClient.Request(
                url: "http://127.0.0.1:\(port)/original",
                method: .POST,
                headers: ["Authorization": "Synthetic fixture"],
                body: .byteBuffer(ByteBuffer(string: "Synthetic fixture"))
            )
            let exchange = HostedAuthoringHTTPExchange.start(
                request: request, client: client, deadline: .now() + .seconds(5), maximumResponseBytes: 4096
            )
            let response = try await exchange.response()
            #expect(response.status == .temporaryRedirect)
            #expect(throws: CertificatePublisher.Failure.refusedRedirect) {
                try CertificatePublisherHTTPTransport.validate(status: response.status)
            }
            #expect(redirects.withLock { $0 } == 0)
        } catch {
            try? await client.shutdown()
            await app.server.shutdown()
            try? await app.asyncShutdown()
            throw error
        }
        try await client.shutdown()
        await app.server.shutdown()
        try await app.asyncShutdown()
    }
}
