// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import SotoSecretsManager
import SotoSTS


enum CertificatePublisherCommand {
    struct Adapter: Sendable {
        let binding: CertificateServingBinding
        let target: any CertificateServingTarget
    }

    enum Dispatch: Equatable {
        case application
        case publisher([String])
    }

    /// Interpret the full argument tail before application or database configuration.
    static func dispatch(_ arguments: [String]) throws -> Dispatch {
        guard let index = arguments.firstIndex(of: "publish-certificate") else {
            return .application
        }
        guard index == arguments.startIndex, !arguments.dropFirst().contains("publish-certificate") else {
            throw CertificatePublisher.Failure.invalidConfiguration
        }
        return .publisher(Array(arguments.dropFirst()))
    }

    /// The deployment must supply a real, authenticated serving adapter and the independent site binding.
    static func run(arguments: [String], adapter: Adapter? = nil) async throws {
        let authorization = try authorization(arguments: arguments)
        guard let adapter else { throw CertificatePublisher.Failure.missingServingAdapter }
        let environment = workloadEnvironment()
        guard let arn = environment["TROVE_TLS_SECRET_ARN"] else { throw CertificatePublisher.Failure.invalidConfiguration }
        let identity = try AWSCertificateStore.Identity(arn: arn, environment: environment)
        guard adapter.binding.site == identity.site else { throw CertificatePublisher.Failure.invalidConfiguration }
        _ = try await adapter.target.verifyActive(adapter.binding)
        let issued = try PublishedCertificate(chain: read("tls.crt"), key: read("tls.key"))
        let transport = CertificatePublisherHTTPTransport(region: identity.secret.region)
        let client = AWSClient(
            credentialProvider: .stsWebIdentityTokenFile(region: identity.secret.region, retryPolicy: .noRetry),
            retryPolicy: .noRetry,
            httpClient: transport
        )
        do {
            try await publish(issued, authorization: authorization, identity: identity, client: client, adapter: adapter)
        } catch {
            try? await client.shutdown()
            try? await transport.shutdown()
            throw CertificatePublisher.Failure.unconfirmed
        }
        do {
            try await client.shutdown()
        } catch {
            try? await transport.shutdown()
            throw CertificatePublisher.Failure.unconfirmed
        }
        try await transport.shutdown()
    }

    private static func publish(
        _ issued: PublishedCertificate,
        authorization: CertificatePublisher.Authorization,
        identity: AWSCertificateStore.Identity,
        client: AWSClient,
        adapter: Adapter
    ) async throws {
        let sts = STS(client: client, region: identity.secret.region)
        try identity.checkCaller(await sts.getCallerIdentity(.init()))
        let service = SecretsManager(client: client, region: identity.secret.region)
        guard service.endpoint + "/" == identity.secret.endpoint.absoluteString else {
            throw CertificatePublisher.Failure.invalidConfiguration
        }
        let store = AWSCertificateStore(identity: identity, service: service)
        let publisher = try CertificatePublisher(store: store, target: adapter.target, binding: adapter.binding)
        _ = try await publisher.publish(issued, authorization: authorization)
    }

    static func authorization(arguments: [String]) throws -> CertificatePublisher.Authorization {
        if arguments == ["--first-use"] {
            return .firstUse
        }
        guard arguments.count == 2, arguments[0] == "--replacing", CertificateHistory.validVersion(arguments[1]) else {
            throw CertificatePublisher.Failure.invalidConfiguration
        }
        return .replacing(arguments[1])
    }

    private static func workloadEnvironment() -> [String: String] {
        var values: [String: String] = [:]
        for name in [
            "TROVE_ENVIRONMENT", "AWS_REGION", "AWS_DEFAULT_REGION", "TROVE_TLS_SECRET_ARN", "TROVE_TLS_HOSTNAME",
            "AWS_ROLE_ARN", "AWS_WEB_IDENTITY_TOKEN_FILE", "AWS_ENDPOINT_URL", "AWS_ENDPOINT_URL_STS", "AWS_ENDPOINT_URL_S3",
            "AWS_ENDPOINT_URL_SECRETS_MANAGER", "AWS_ENDPOINT_URL_SECRETSMANAGER"
        ] {
            if let value = getenv(name) {
                values[name] = String(cString: value)
            }
        }
        return values
    }

    private static func read(_ name: String) throws -> String {
        let file = try FileHandle(forReadingFrom: URL(fileURLWithPath: "/var/run/trove/tls-issued/" + name))
        defer { try? file.close() }
        guard let data = try file.read(upToCount: 65_537), !data.isEmpty, data.count <= 65_536,
              let value = String(data: data, encoding: .utf8) else { throw CertificatePublisher.Failure.invalidIdentity }
        return value
    }
}
