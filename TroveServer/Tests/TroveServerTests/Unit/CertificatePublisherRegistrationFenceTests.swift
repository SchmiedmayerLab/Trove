// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import NIOCore
import NIOHTTP1
import SotoSecretsManager
import Testing
@testable import TroveServer


struct CertificateRegistrationFenceTests {
    private typealias Fixture = CertificatePublisherTests.Fixture
    private typealias Store = CertificatePublisherTests.Store

    enum ChangedTag: String, CaseIterable, Sendable {
        case generation = "ActiveGeneration"
        case cluster = "ClusterUID"
        case serving = "ServingSecretUID"
        case bootstrap = "ServingBootstrap"
        case intent = "BootstrapIntent"
    }

    enum Mutation: CaseIterable, Sendable {
        case stage
        case promote
        case clear
    }

    /// A scripted Soto transport with synthetic credentials and no network access.
    private actor AWSProbe: AWSHTTPClient {
        let binding = CertificatePublisherTests.binding
        let changedTag: ChangedTag
        let changeAt: Int
        let pair: PublishedCertificate
        let currentVersion: String
        let previousVersion: String?
        let initialBootstrap: CertificateServingRegistration.Bootstrap
        var changeEnabled = true
        var descriptions = 0
        var operations: [String] = []

        init(
            pair: PublishedCertificate,
            changedTag: ChangedTag,
            changeAt: Int,
            initialBootstrap: CertificateServingRegistration.Bootstrap = .empty,
            currentVersion: String = CertificatePublisherTests.original,
            previousVersion: String? = nil
        ) {
            self.pair = pair
            self.changedTag = changedTag
            self.changeAt = changeAt
            self.initialBootstrap = initialBootstrap
            self.currentVersion = currentVersion
            self.previousVersion = previousVersion
        }

        func restoreOriginalRegistration() {
            changeEnabled = false
        }

        func execute(request: AWSHTTPRequest, timeout: TimeAmount, logger: Logger) async throws -> AWSHTTPResponse {
            let target = try #require(request.headers.first(name: "x-amz-target"))
            let operation = try #require(target.split(separator: ".").last.map(String.init))
            operations.append(operation)
            let current = currentVersion
            var labels = [current: ["AWSCURRENT"]]
            if let previousVersion {
                labels[previousVersion] = ["AWSPREVIOUS"]
            }
            let response: [String: Any]
            switch operation {
            case "DescribeSecret":
                descriptions += 1
                var tags = [
                    "Environment": binding.site.environment, "Hostname": binding.site.hostname, "managed-by": "external-secrets",
                    "ActiveGeneration": binding.generation, "ClusterUID": binding.clusterUID,
                    "ServingSecretUID": binding.servingSecretUID, "ServingBootstrap": initialBootstrap.rawValue,
                    "BootstrapIntent": "registered:\(binding.generation):\(binding.clusterUID):\(binding.servingSecretUID):\(initialBootstrap.rawValue)"
                ]
                if changeEnabled && descriptions == changeAt {
                    let opposite: CertificateServingRegistration.Bootstrap = initialBootstrap == .empty ? .ready : .empty
                    tags[changedTag.rawValue] = changedTag == .bootstrap ? opposite.rawValue : "changed"
                }
                response = [
                    "ARN": binding.site.arn, "Name": "tls-certificate", "VersionIdsToStages": labels,
                    "Tags": tags.map { ["Key": $0.key, "Value": $0.value] }
                ]
            case "ListSecretVersionIds":
                response = [
                    "ARN": binding.site.arn, "Name": "tls-certificate",
                    "Versions": labels.map { version, stages in
                        let created = version == current ? 1_700_000_000 : 1_699_999_999
                        return ["VersionId": version, "VersionStages": stages, "CreatedDate": created] as [String: Any]
                    }
                ]
            case "GetSecretValue":
                response = [
                    "ARN": binding.site.arn, "Name": "tls-certificate", "VersionId": current, "VersionStages": ["AWSCURRENT"],
                    "SecretString": try pair.encoded()
                ]
            default:
                Issue.record("Unexpected AWS mutation")
                throw CertificatePublisher.Failure.unconfirmed
            }
            let bytes = try JSONSerialization.data(withJSONObject: response)
            return .init(status: .ok, headers: ["Content-Type": "application/x-amz-json-1.1"], body: .init(buffer: ByteBuffer(data: bytes)))
        }
    }

    private actor KubeProbe {
        let binding = CertificatePublisherTests.binding
        let before: ServingCertificateSnapshot
        var patches = 0
        var servingReads = 0

        init(before: ServingCertificateSnapshot? = nil) {
            let binding = CertificatePublisherTests.binding
            self.before = before ?? .init(binding: binding, uid: binding.servingSecretUID, resourceVersion: "empty", content: .empty)
        }

        func execute(_ request: KubernetesCertificateRequest) throws -> Data {
            switch request {
            case .cluster:
                return try JSONSerialization.data(withJSONObject: [
                    "apiVersion": "v1", "kind": "Namespace",
                    "metadata": ["name": "kube-system", "uid": binding.clusterUID, "resourceVersion": "1"]
                ])
            case .serving:
                servingReads += 1
                var annotations = [KubernetesCertificateServingTarget.generationAnnotation: binding.generation]
                if let version = before.version {
                    annotations[KubernetesCertificateServingTarget.versionAnnotation] = version
                }
                let chain = before.pair.map { Data($0.chain.utf8).base64EncodedString() } ?? ""
                let key = before.pair.map { Data($0.key.utf8).base64EncodedString() } ?? ""
                return try JSONSerialization.data(withJSONObject: [
                    "apiVersion": "v1", "kind": "Secret", "type": "kubernetes.io/tls",
                    "metadata": [
                        "name": binding.secretName, "namespace": binding.namespace, "uid": before.uid, "resourceVersion": before.resourceVersion,
                        "annotations": annotations
                    ],
                    "data": ["tls.crt": chain, "tls.key": key]
                ])
            case .patch:
                patches += 1
                throw CertificatePublisher.Failure.conflict
            }
        }
    }

    private static func withStore(
        probe: AWSProbe, body: (AWSCertificateStore) async throws -> Void
    ) async throws {
        let identity = try AWSCertificateStore.Identity(arn: CertificatePublisherTests.site.arn, environment: [
            "TROVE_ENVIRONMENT": CertificatePublisherTests.site.environment, "TROVE_TLS_HOSTNAME": CertificatePublisherTests.site.hostname,
            "AWS_REGION": "us-west-2", "AWS_ROLE_ARN": "arn:aws:iam::123456789012:role/trove-staging-certpub-0123456789abcdef0123456789abcdef",
            "AWS_WEB_IDENTITY_TOKEN_FILE": "/projected/token"
        ])
        let client = AWSClient(
            credentialProvider: .static(accessKeyId: "fixture-access", secretAccessKey: "fixture-key"),
            retryPolicy: .noRetry,
            httpClient: probe
        )
        do {
            let service = SecretsManager(client: client, region: identity.secret.region)
            let store = try await AWSCertificateStore.connect(identity: identity, service: service, generation: "generation")
            try await body(store)
        } catch {
            try? await client.shutdown()
            throw error
        }
        try await client.shutdown()
    }

    @Test(arguments: ChangedTag.allCases)
    func historyFailureRevokesStoreEvenIfOldRegistrationReappears(change: ChangedTag) async throws {
        let fixture = try Fixture()
        let probe = AWSProbe(pair: fixture.old, changedTag: change, changeAt: 2)
        try await Self.withStore(probe: probe) { store in
            await #expect(throws: CertificatePublisher.Failure.conflict) { _ = try await store.history() }
            // The next scripted DescribeSecret would show the older registration again; the store stays revoked.
            await #expect(throws: CertificatePublisher.Failure.conflict) {
                _ = try await store.read(version: CertificatePublisherTests.original, stage: CertificateHistory.currentLabel)
            }
            await #expect(throws: CertificatePublisher.Failure.conflict) {
                try await store.promote(version: CertificatePublisherTests.other, replacing: CertificatePublisherTests.original)
            }
        }
        #expect(await probe.operations == ["DescribeSecret", "DescribeSecret"])
    }
}


extension CertificateRegistrationFenceTests {
    @Test(arguments: Mutation.allCases)
    func eachMutationChecksTheRegistrationBeforeSubmission(mutation: Mutation) async throws {
        let fixture = try Fixture()
        let probe = AWSProbe(pair: fixture.old, changedTag: .cluster, changeAt: 2)
        let candidate = CertificateCandidate(version: CertificatePublisherTests.other, predecessor: CertificatePublisherTests.original)
        try await Self.withStore(probe: probe) { store in
            await #expect(throws: CertificatePublisher.Failure.conflict) {
                switch mutation {
                case .stage:
                    try await store.stage(fixture.new, candidate: candidate)
                case .promote:
                    try await store.promote(version: candidate.version, replacing: CertificatePublisherTests.original)
                case .clear:
                    try await store.clearCandidate(candidate)
                }
            }
        }
        #expect(await probe.operations == ["DescribeSecret", "DescribeSecret"])
    }

    @Test(arguments: [3, 4, 5, 8])
    func changedRegistrationBlocksSensitiveReadsAndPatch(changeAt: Int) async throws {
        let fixture = try Fixture()
        let capture = CertificatePublisherTests.Target()
        let source = Store(fixture.old)
        let publisher = try fixture.publisher(source, capture)
        _ = try await publisher.restore(version: CertificatePublisherTests.original)
        let confirmed = try #require(await capture.lastConfirmation)

        // 3: before the serving Secret GET, 4: install history, 5: before GetSecretValue, 8: final check before PATCH.
        let probe = AWSProbe(pair: fixture.old, changedTag: .serving, changeAt: changeAt)
        let kube = KubeProbe()
        try await Self.withStore(probe: probe) { store in
            let target = KubernetesCertificateServingTarget(
                binding: store.binding,
                store: store,
                registration: { try await store.registration() },
                request: { try await kube.execute($0) }
            )
            let before = ServingCertificateSnapshot(
                binding: store.binding, uid: store.binding.servingSecretUID, resourceVersion: "empty", content: .empty
            )
            await #expect(throws: CertificatePublisher.Failure.conflict) {
                try await target.install(confirmed, replacing: before, for: store.binding)
            }
        }
        let operations = await probe.operations
        #expect(operations.filter { $0 == "GetSecretValue" }.count == (changeAt == 8 ? 1 : 0))
        #expect(operations.last == "DescribeSecret")
        #expect(await kube.patches == 0)
        if changeAt == 3 {
            #expect(await kube.servingReads == 0)
        }
    }

    @Test(arguments: [CertificateServingRegistration.Bootstrap.ready, .empty], [3, 8])
    func bootstrapModeChangeRevokesBeforeServingGetOrPatch(
        initial: CertificateServingRegistration.Bootstrap, changeAt: Int
    ) async throws {
        let fixture = try Fixture()
        let source = Store(fixture.old)
        let previous = CertificatePublisherTests.serving(fixture.old)
        let capture = initial == .ready ? CertificatePublisherTests.Target(previous) : CertificatePublisherTests.Target()
        let publisher = try fixture.publisher(source, capture)
        if initial == .ready {
            _ = try await publisher.publish(fixture.new, authorization: .replacing(CertificatePublisherTests.original))
        } else {
            _ = try await publisher.restore(version: CertificatePublisherTests.original)
        }
        let confirmed = try #require(await capture.lastConfirmation)
        let probe = AWSProbe(
            pair: confirmed.pair,
            changedTag: .bootstrap,
            changeAt: changeAt,
            initialBootstrap: initial,
            currentVersion: confirmed.version,
            previousVersion: initial == .ready ? CertificatePublisherTests.original : nil
        )
        let kube = KubeProbe(before: initial == .ready ? previous : nil)
        try await Self.withStore(probe: probe) { store in
            let target = KubernetesCertificateServingTarget(
                binding: store.binding,
                store: store,
                registration: { try await store.registration() },
                request: { try await kube.execute($0) }
            )
            let before = kube.before
            await #expect(throws: CertificatePublisher.Failure.conflict) {
                try await target.install(confirmed, replacing: before, for: store.binding)
            }
            let requests = await probe.operations
            let servingReads = await kube.servingReads
            // Provisioning restores the original tag. This worker must never resume or make another AWS/Kube request.
            await probe.restoreOriginalRegistration()
            await #expect(throws: CertificatePublisher.Failure.conflict) {
                _ = try await target.snapshot(for: store.binding)
            }
            await #expect(throws: CertificatePublisher.Failure.conflict) {
                try await target.install(confirmed, replacing: before, for: store.binding)
            }
            #expect(await probe.operations == requests)
            #expect(await kube.servingReads == servingReads)
        }
        let operations = await probe.operations
        #expect(operations.filter { $0 == "GetSecretValue" }.count == (changeAt == 8 ? 1 : 0))
        #expect(operations.last == "DescribeSecret")
        #expect(await kube.patches == 0)
        if changeAt == 3 {
            #expect(await kube.servingReads == 0)
        }
    }
}
