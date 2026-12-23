// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import AsyncHTTPClient
import Foundation
import NIOCore
import NIOHTTP1
import NIOSSL
import Synchronization
import Testing
@testable import TroveServer
import Vapor


struct KubernetesPublisherTransportTests {
    @Test
    func fixedPathsAndRedirectRefusal() throws {
        let cluster = try KubernetesCertificateHTTPTransport.prepare(.cluster, token: "fixture-token")
        let serving = try KubernetesCertificateHTTPTransport.prepare(.serving, token: "fixture-token")
        let patch = try KubernetesCertificateHTTPTransport.prepare(.patch(Data("[]".utf8)), token: "fixture-token")
        #expect(cluster.url.absoluteString == "https://kubernetes.default.svc/api/v1/namespaces/kube-system")
        #expect(serving.url.absoluteString == "https://kubernetes.default.svc/api/v1/namespaces/trove/secrets/trove-main-tls-secret")
        #expect(patch.url == serving.url)
        #expect(cluster.method == .GET)
        #expect(serving.method == .GET)
        #expect(patch.method == .PATCH)
        #expect(patch.headers.first(name: "Content-Type") == "application/json-patch+json")
        for status in [HTTPResponseStatus.movedPermanently, .found, .temporaryRedirect, .permanentRedirect] {
            #expect(throws: CertificatePublisher.Failure.refusedRedirect) {
                try KubernetesCertificateHTTPTransport.validate(status: status)
            }
        }
        for status in [HTTPResponseStatus.notFound, .conflict, .unprocessableEntity] {
            #expect(throws: CertificatePublisher.Failure.conflict) {
                try KubernetesCertificateHTTPTransport.validate(status: status)
            }
        }
        #expect(throws: CertificatePublisher.Failure.invalidConfiguration) {
            try KubernetesCertificateHTTPTransport.prepare(.serving, token: "bad\r\ntoken")
        }
        #expect(throws: CertificatePublisher.Failure.requestTooLarge) {
            try KubernetesCertificateHTTPTransport.prepare(.patch(Data(repeating: 0, count: 262_145)), token: "fixture-token")
        }
    }

    @Test
    func dedicatedClientDoesNotFollowRedirect() async throws {
        let fixture = try TransportCertificates()
        let roots = try NIOSSLCertificate.fromPEMBytes(Array(fixture.authority))
        let redirects = Mutex(0)
        let app = try await Application.make(.testing)
        let client = try HTTPClient(configuration: KubernetesCertificateHTTPTransport.configuration(roots: roots))
        app.on(.PATCH, "original") { request in
            request.redirect(to: "/redirect-target", redirectType: .temporary)
        }
        app.on(.PATCH, "redirect-target") { _ in
            redirects.withLock { $0 += 1 }
            return HTTPStatus.ok
        }
        do {
            try await app.server.start(address: .hostname("127.0.0.1", port: 0))
            let port = try #require(app.http.server.shared.localAddress?.port)
            let request = try HTTPClient.Request(
                url: "http://127.0.0.1:\(port)/original",
                method: .PATCH,
                headers: ["Authorization": "Bearer fixture-token"],
                body: .byteBuffer(ByteBuffer(string: "synthetic"))
            )
            let exchange = HostedAuthoringHTTPExchange.start(
                request: request, client: client, deadline: .now() + .seconds(5), maximumResponseBytes: 4096
            )
            let response = try await exchange.response()
            #expect(response.status == .temporaryRedirect)
            #expect(redirects.withLock { $0 } == 0)
            #expect(throws: CertificatePublisher.Failure.refusedRedirect) {
                try KubernetesCertificateHTTPTransport.validate(status: response.status)
            }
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
