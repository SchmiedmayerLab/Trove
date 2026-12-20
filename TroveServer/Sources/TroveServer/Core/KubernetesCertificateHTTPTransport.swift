// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import AsyncHTTPClient
import Foundation
import NIOCore
import NIOHTTP1
import NIOSSL


/// The only Kubernetes API requests the publisher can construct.
enum KubernetesCertificateRequest: Sendable {
    case cluster
    case serving
    case patch(Data)

    private static let endpoint = "https://kubernetes.default.svc"

    var url: String {
        switch self {
        case .cluster:
            Self.endpoint + "/api/v1/namespaces/kube-system"
        case .serving, .patch:
            Self.endpoint + "/api/v1/namespaces/trove/secrets/trove-main-tls-secret"
        }
    }
}


struct KubernetesCertificateHTTPTransport: Sendable {
    static let maximumBytes = 262_144
    private static let credentialsDirectory = "/var/run/secrets/kubernetes.io/serviceaccount/"
    private let client: HTTPClient

    init() throws {
        let caBytes = try Self.readMounted(Self.credentialsDirectory + "ca.crt", maximum: Self.maximumBytes)
        let roots = try NIOSSLCertificate.fromPEMBytes(Array(caBytes))
        client = HTTPClient(configuration: try Self.configuration(roots: roots))
    }

    static func configuration(roots: [NIOSSLCertificate]) throws -> HTTPClient.Configuration {
        guard !roots.isEmpty else { throw CertificatePublisher.Failure.invalidConfiguration }
        var tls = TLSConfiguration.makeClientConfiguration()
        tls.minimumTLSVersion = .tlsv12
        tls.certificateVerification = .fullVerification
        tls.trustRoots = .certificates(roots)
        return .init(tlsConfiguration: tls, redirectConfiguration: .disallow)
    }

    static func prepare(_ request: KubernetesCertificateRequest, token: String) throws -> HTTPClient.Request {
        guard (1...16_384).contains(token.utf8.count), token.utf8.allSatisfy({
            $0 == 45 || $0 == 46 || $0 == 95 || (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
        }) else { throw CertificatePublisher.Failure.invalidConfiguration }
        var headers: HTTPHeaders = ["Authorization": "Bearer " + token, "Accept": "application/json"]
        switch request {
        case .cluster, .serving:
            return try .init(url: request.url, method: .GET, headers: headers)
        case .patch(let data):
            guard !data.isEmpty, data.count <= maximumBytes else { throw CertificatePublisher.Failure.requestTooLarge }
            headers.add(name: "Content-Type", value: "application/json-patch+json")
            return try .init(url: request.url, method: .PATCH, headers: headers, body: .byteBuffer(ByteBuffer(data: data)))
        }
    }

    static func validate(status: HTTPResponseStatus) throws {
        if (300...399).contains(status.code) { throw CertificatePublisher.Failure.refusedRedirect }
        if [404, 409, 422].contains(status.code) { throw CertificatePublisher.Failure.conflict }
        guard status == .ok else { throw CertificatePublisher.Failure.unconfirmed }
    }

    private static func readMounted(_ path: String, maximum: Int) throws -> Data {
        let file = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
        defer { try? file.close() }
        guard let bytes = try file.read(upToCount: maximum + 1), !bytes.isEmpty, bytes.count <= maximum else {
            throw CertificatePublisher.Failure.invalidConfiguration
        }
        return bytes
    }

    func execute(_ request: KubernetesCertificateRequest) async throws -> Data {
        let deadline = NIODeadline.now() + .seconds(10)
        // Kubelet rotates the projected token. Read the current mounted value for each request.
        let tokenBytes = try Self.readMounted(Self.credentialsDirectory + "token", maximum: 16_384)
        guard let token = String(data: tokenBytes, encoding: .utf8) else { throw CertificatePublisher.Failure.invalidConfiguration }
        let prepared = try Self.prepare(request, token: token)
        try Task.checkCancellation()
        guard NIODeadline.now() < deadline else { throw CertificatePublisher.Failure.unconfirmed }
        let exchange = HostedAuthoringHTTPExchange.start(
            request: prepared, client: client, deadline: deadline, maximumResponseBytes: Self.maximumBytes
        )
        let response = try await exchange.response()
        try Self.validate(status: response.status)
        guard NIODeadline.now() < deadline, let body = response.body, body.readableBytes <= Self.maximumBytes else {
            throw CertificatePublisher.Failure.unconfirmed
        }
        return Data(body.readableBytesView)
    }

    func shutdown() async throws {
        try await client.shutdown()
    }
}
