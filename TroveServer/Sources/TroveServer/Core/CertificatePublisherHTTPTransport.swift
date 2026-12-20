// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import AsyncHTTPClient
import Foundation
import NIOCore
import NIOHTTP1
import NIOSSL
import SotoSecretsManager


/// Isolated HTTP client for publisher web identity and certificate storage. Never follow a redirect carrying either credential.
struct CertificatePublisherHTTPTransport: AWSHTTPClient {
    static let maximumBodyBytes = 262_144

    static var configuration: HTTPClient.Configuration {
        var tls = TLSConfiguration.makeClientConfiguration()
        tls.minimumTLSVersion = .tlsv12
        return .init(tlsConfiguration: tls, redirectConfiguration: .disallow)
    }

    private let client: HTTPClient
    private let hosts: Set<String>

    init(region: Region) {
        let suffix = region.partition.dnsSuffix
        hosts = ["sts.\(region.rawValue).\(suffix)", "secretsmanager.\(region.rawValue).\(suffix)"]
        client = HTTPClient(configuration: Self.configuration)
    }

    static func validate(request: AWSHTTPRequest, hosts: Set<String>) throws {
        let url = request.url
        guard request.method == .POST, let host = url.host, hosts.contains(host),
              url.absoluteString == "https://\(host)/" else {
            throw CertificatePublisher.Failure.invalidConfiguration
        }
    }

    static func prepare(request: AWSHTTPRequest, hosts: Set<String>) async throws -> HTTPClient.Request {
        try validate(request: request, hosts: hosts)
        // The pinned STS and Secrets Manager operations construct buffered bodies. A streaming producer
        // could suspend indefinitely before the HTTP exchange, so do not iterate it.
        guard !request.body.isStreaming else { throw CertificatePublisher.Failure.streamingRequest }
        let body = try await request.body.collect(upTo: maximumBodyBytes)
        // Soto returns already buffered bodies directly, so the collection limit alone is insufficient.
        guard body.readableBytes <= maximumBodyBytes else { throw CertificatePublisher.Failure.requestTooLarge }
        return try HTTPClient.Request(
            url: request.url.absoluteString, method: .POST, headers: request.headers, body: .byteBuffer(body)
        )
    }

    static func validate(status: HTTPResponseStatus) throws {
        guard !(300...399).contains(status.code) else { throw CertificatePublisher.Failure.refusedRedirect }
    }

    func shutdown() async throws {
        try await client.shutdown()
    }

    func execute(request: AWSHTTPRequest, timeout: TimeAmount, logger: Logger) async throws -> AWSHTTPResponse {
        let deadline = NIODeadline.now() + min(timeout, .seconds(10))
        let prepared = try await Self.prepare(request: request, hosts: hosts)
        try Task.checkCancellation()
        guard NIODeadline.now() < deadline else { throw CertificatePublisher.Failure.unconfirmed }
        let exchange = HostedAuthoringHTTPExchange.start(
            request: prepared, client: client, deadline: deadline, maximumResponseBytes: Self.maximumBodyBytes
        )
        let response = try await exchange.response()
        try Self.validate(status: response.status)
        guard NIODeadline.now() < deadline else { throw CertificatePublisher.Failure.unconfirmed }
        return .init(status: response.status, headers: response.headers, body: .init(buffer: response.body ?? ByteBuffer()))
    }
}
