// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import SotoSecretsManager
import SotoSTS
import X509


enum CertificatePublisherCommand {
    struct Configuration: Sendable {
        let identity: AWSCertificateStore.Identity
        let generation: String

        init(environment: [String: String]) throws {
            guard let arn = environment["TROVE_TLS_SECRET_ARN"], let generation = environment["TROVE_TLS_ACTIVE_GENERATION"],
                  CertificateServingRegistration.validIdentifier(generation) else { throw CertificatePublisher.Failure.invalidConfiguration }
            identity = try AWSCertificateStore.Identity(arn: arn, environment: environment)
            self.generation = generation
        }
    }

    struct Adapter: Sendable {
        let binding: CertificateServingBinding
        let store: any CertificatePublicationStore
        let target: any CertificateServingTarget
        let roots: CertificateStore
    }

    enum Dispatch: Equatable {
        case application
        case publisher([String])
    }

    enum Mode: Equatable {
        case automatic
        case publication(CertificatePublisher.Authorization)
        case restore(String)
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

    static func mode(arguments: [String]) throws -> Mode {
        if arguments.isEmpty || arguments == ["--automatic"] {
            return .automatic
        }
        if arguments == ["--first-use"] {
            return .publication(.firstUse)
        }
        guard arguments.count == 2, CertificateHistory.validVersion(arguments[1]) else {
            throw CertificatePublisher.Failure.invalidConfiguration
        }
        switch arguments[0] {
        case "--replacing":
            return .publication(.replacing(arguments[1]))
        case "--restore":
            return .restore(arguments[1])
        default:
            throw CertificatePublisher.Failure.invalidConfiguration
        }
    }

    /// Credential, PEM and service errors can contain sensitive values. Only the publisher's own failure is named.
    static func failureMessage(_ error: any Error) -> String {
        guard let failure = error as? CertificatePublisher.Failure else {
            return "Certificate publication failed."
        }
        return "Certificate publication failed: \(failure.rawValue)."
    }

    static func run(arguments: [String]) async throws {
        let mode = try mode(arguments: arguments)
        let configuration = try Configuration(environment: workloadEnvironment())
        let identity = configuration.identity
        let transport = CertificatePublisherHTTPTransport(region: identity.secret.region)
        let client = AWSClient(
            credentialProvider: .stsWebIdentityTokenFile(region: identity.secret.region, retryPolicy: .noRetry),
            retryPolicy: .noRetry,
            httpClient: transport
        )
        do {
            try await run(mode: mode, configuration: configuration, client: client)
        } catch {
            try? await client.shutdown()
            try? await transport.shutdown()
            throw (error as? CertificatePublisher.Failure) ?? CertificatePublisher.Failure.unconfirmed
        }
        do {
            try await client.shutdown()
        } catch {
            try? await transport.shutdown()
            throw CertificatePublisher.Failure.unconfirmed
        }
        try await transport.shutdown()
    }

    private static func run(mode: Mode, configuration: Configuration, client: AWSClient) async throws {
        let identity = configuration.identity
        let sts = STS(client: client, region: identity.secret.region)
        try identity.checkCaller(await sts.getCallerIdentity(.init()))
        let service = SecretsManager(client: client, region: identity.secret.region)
        let store = try await AWSCertificateStore.connect(identity: identity, service: service, generation: configuration.generation)
        let transport = try KubernetesCertificateHTTPTransport()
        do {
            let target = KubernetesCertificateServingTarget(
                binding: store.binding,
                store: store,
                registration: { try await store.registration() },
                request: { try await transport.execute($0) }
            )
            let adapter = Adapter(binding: store.binding, store: store, target: target, roots: .systemTrustRoots)
            let version = try await reconcile(mode: mode, adapter: adapter, issued: {
                try PublishedCertificate(chain: read("tls.crt"), key: read("tls.key"))
            })
            let history = try await store.history()
            guard history.current == version else { throw CertificatePublisher.Failure.unconfirmed }
            print("Confirmed TLS version \(version)")
            if !history.candidates.isEmpty {
                // Version IDs are safe to report. Active candidate retirement requires a separate operator fence.
                print("Remaining candidate versions: \(history.candidates.map(\.version).sorted().joined(separator: ", "))")
            }
            try await transport.shutdown()
        } catch {
            try? await transport.shutdown()
            throw error
        }
    }

    static func reconcile(mode: Mode, adapter: Adapter, issued: @Sendable () throws -> PublishedCertificate) async throws -> String {
        let publisher = try CertificatePublisher(
            store: adapter.store, target: adapter.target, binding: adapter.binding, roots: adapter.roots
        )
        let authority = try await adapter.target.verifyActive(adapter.binding)
        switch mode {
        case .publication(let authorization):
            if authorization == .firstUse {
                guard authority.permitsEmpty else { throw CertificatePublisher.Failure.conflict }
            }
            return try await publisher.publish(issued(), authorization: authorization)
        case .restore(let version):
            // Explicit operator recovery reads only the pinned AWS version and the registered serving target.
            return try await publisher.restore(version: version)
        case .automatic:
            let snapshot = try await adapter.target.snapshot(for: adapter.binding)
            let history = try await adapter.store.history()
            guard authority.matches(snapshot), let serving = snapshot.version, let current = history.current else {
                throw CertificatePublisher.Failure.conflict
            }
            if serving == current {
                return try await publisher.publish(issued(), authorization: .replacing(current))
            }
            // A durable promotion interrupted before handoff must finish before processing another issuance.
            guard serving == history.previous else { throw CertificatePublisher.Failure.conflict }
            return try await publisher.restore(version: current, allowEmpty: false)
        }
    }

    private static func workloadEnvironment() -> [String: String] {
        var values: [String: String] = [:]
        for name in [
            "TROVE_ENVIRONMENT", "AWS_REGION", "AWS_DEFAULT_REGION", "TROVE_TLS_SECRET_ARN", "TROVE_TLS_HOSTNAME",
            "TROVE_TLS_ACTIVE_GENERATION", "AWS_ROLE_ARN", "AWS_WEB_IDENTITY_TOKEN_FILE", "AWS_ENDPOINT_URL", "AWS_ENDPOINT_URL_STS",
            "AWS_ENDPOINT_URL_S3", "AWS_ENDPOINT_URL_SECRETS_MANAGER", "AWS_ENDPOINT_URL_SECRETSMANAGER"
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
