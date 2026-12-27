// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import NIOCore
import NIOHTTP1
import SotoSecretsManager
import Synchronization
import Testing
@testable import TroveServer


struct CertificatePublisherSettlingTests {
    private typealias Fixture = CertificatePublisherTests.Fixture
    private typealias Failure = CertificatePublisher.Failure

    /// How long each kind of read still answers with the state before a write.
    struct Lag: Sendable {
        static let none = Lag()
        static let permanent = Duration.seconds(1_000_000)

        var description = Duration.zero
        var listing = Duration.zero
        var value = Duration.zero
    }

    /// The writes of one renewal in their order, after the state that the process finds.
    enum Write: Int, CaseIterable, Sendable {
        case earlier
        case stage
        case promotion
        case clearing
    }

    /// Time passes only while the publisher waits.
    private final class ManualClock: Sendable {
        static let start = ContinuousClock.now

        private let time = Mutex(ManualClock.start)

        var now: ContinuousClock.Instant { time.withLock { $0 } }
        var elapsed: Duration { Self.start.duration(to: now) }

        func budget() -> CertificateSettlingBudget {
            .init(now: { self.now }, sleep: { duration in self.time.withLock { $0 += duration } })
        }
    }

    /// Secrets Manager with separately delayed reads. Every write applies at once.
    private actor EventualSecrets: AWSHTTPClient {
        struct MissingLabel: Error {}

        struct Version {
            var labels: [String]
            let created: Double
            let value: String
        }

        struct State {
            let written: ContinuousClock.Instant
            let lag: Lag
            var versions: [String: Version]
        }

        let clock: ManualClock
        let lags: [Write: Lag]
        let revocation: Duration
        var states: [State]
        var writes: [String] = []

        init(_ initial: PublishedCertificate, clock: ManualClock, lags: [Write: Lag], revocation: Duration = Lag.permanent) throws {
            self.clock = clock
            self.lags = lags
            self.revocation = revocation
            let current = Version(
                labels: [CertificateHistory.currentLabel], created: Date().timeIntervalSince1970 - 172_800, value: try initial.encoded()
            )
            let retired = CertificatePublisherTests.other
            let candidate = CertificateCandidate(version: retired, predecessor: String(repeating: "c", count: 32))
            var versions = [
                CertificatePublisherTests.original: current,
                retired: Version(labels: [candidate.label], created: current.created - 60, value: current.value)
            ]
            let before = State(written: clock.now - Lag.permanent, lag: .none, versions: versions)
            versions[retired]?.labels = []
            states = [before, State(written: clock.now, lag: lags[.earlier] ?? .none, versions: versions)]
        }

        private func versions(after lag: KeyPath<Lag, Duration>) -> [String: Version] {
            states.last { $0.written + $0.lag[keyPath: lag] <= clock.now }?.versions ?? [:]
        }

        private func write(_ operation: String, _ change: (inout [String: Version]) -> Void) {
            writes.append(operation)
            guard var versions = states.last?.versions else {
                return
            }
            change(&versions)
            let lag = Write(rawValue: writes.count).flatMap { lags[$0] } ?? .none
            states.append(State(written: clock.now, lag: lag, versions: versions))
        }

        private func description() -> [String: Any] {
            let binding = CertificatePublisherTests.binding
            let tags = [
                "Environment": binding.site.environment, "Hostname": binding.site.hostname, "managed-by": "external-secrets",
                "ActiveGeneration": clock.elapsed < revocation ? binding.generation : "revoked", "ClusterUID": binding.clusterUID,
                "ServingSecretUID": binding.servingSecretUID, "ServingBootstrap": "ready",
                "BootstrapIntent": "registered:\(binding.generation):\(binding.clusterUID):\(binding.servingSecretUID):ready"
            ]
            return [
                "VersionIdsToStages": versions(after: \.description).mapValues(\.labels).filter { !$0.value.isEmpty },
                "Tags": tags.map { ["Key": $0.key, "Value": $0.value] }
            ]
        }

        private func listing() -> [String: Any] {
            let versions = versions(after: \.listing).map { version, content in
                ["VersionId": version, "VersionStages": content.labels, "CreatedDate": content.created] as [String: Any]
            }
            return ["Versions": versions]
        }

        private func value(_ input: [String: Any]) throws -> [String: Any] {
            let version = try #require(input["VersionId"] as? String)
            let stage = try #require(input["VersionStage"] as? String)
            guard let content = versions(after: \.value)[version], content.labels.contains(stage) else {
                throw MissingLabel()
            }
            return ["VersionId": version, "VersionStages": content.labels, "SecretString": content.value]
        }

        private func put(_ input: [String: Any]) throws -> [String: Any] {
            let version = try #require(input["ClientRequestToken"] as? String)
            let labels = try #require(input["VersionStages"] as? [String])
            let value = try #require(input["SecretString"] as? String)
            write("stage") { $0[version] = Version(labels: labels, created: Date().timeIntervalSince1970, value: value) }
            return ["VersionId": version, "VersionStages": labels]
        }

        private func move(_ input: [String: Any]) throws -> [String: Any] {
            let label = try #require(input["VersionStage"] as? String)
            let former = try #require(input["RemoveFromVersionId"] as? String)
            guard let version = input["MoveToVersionId"] as? String else {
                write("clear") { $0[former]?.labels.removeAll { $0 == label } }
                return [:]
            }
            write("promote") { versions in
                for key in versions.keys {
                    versions[key]?.labels.removeAll { $0 == label || $0 == CertificateHistory.previousLabel }
                }
                versions[former]?.labels.append(CertificateHistory.previousLabel)
                versions[version]?.labels.append(label)
            }
            return [:]
        }

        private func respond(to operation: String?, _ input: [String: Any]) throws -> [String: Any] {
            switch operation {
            case "DescribeSecret":
                return description()
            case "ListSecretVersionIds":
                return listing()
            case "GetSecretValue":
                return try value(input)
            case "PutSecretValue":
                return try put(input)
            case "UpdateSecretVersionStage":
                return try move(input)
            default:
                Issue.record("Unexpected AWS operation")
                throw Failure.unconfirmed
            }
        }

        func execute(request: AWSHTTPRequest, timeout: TimeAmount, logger: Logger) async throws -> AWSHTTPResponse {
            let body = try await request.body.collect(upTo: 65_536)
            let input = try #require(try JSONSerialization.jsonObject(with: Data(body.readableBytesView)) as? [String: Any])
            let target = try #require(request.headers.first(name: "x-amz-target"))
            var status = HTTPResponseStatus.ok
            var response: [String: Any]
            do {
                response = try respond(to: target.split(separator: ".").last.map(String.init), input)
                response["ARN"] = CertificatePublisherTests.site.arn
                response["Name"] = "tls-certificate"
            } catch is MissingLabel {
                status = .badRequest
                response = ["__type": "ResourceNotFoundException", "Message": "The version has no such label."]
            }
            let bytes = try JSONSerialization.data(withJSONObject: response)
            return .init(
                status: status, headers: ["Content-Type": "application/x-amz-json-1.1"], body: .init(buffer: ByteBuffer(bytes: bytes))
            )
        }
    }

    /// One publisher process: its own connection to the store and its own budget.
    private static func withStore(
        _ secrets: EventualSecrets, clock: ManualClock, body: (AWSCertificateStore) async throws -> Void
    ) async throws {
        let site = CertificatePublisherTests.site
        let identity = try AWSCertificateStore.Identity(arn: site.arn, environment: [
            "TROVE_ENVIRONMENT": site.environment, "TROVE_TLS_HOSTNAME": site.hostname, "AWS_REGION": "us-west-2",
            "AWS_ROLE_ARN": "arn:aws:iam::123456789012:role/trove-staging-certpub-0123456789abcdef0123456789abcdef",
            "AWS_WEB_IDENTITY_TOKEN_FILE": "/projected/token"
        ])
        let client = AWSClient(
            credentialProvider: .static(accessKeyId: "fixture-access", secretAccessKey: "fixture-key"),
            retryPolicy: .noRetry,
            httpClient: secrets
        )
        do {
            let service = SecretsManager(client: client, region: identity.secret.region)
            try await body(await AWSCertificateStore.connect(
                identity: identity, service: service, generation: "generation", settling: clock.budget()
            ))
        } catch {
            try? await client.shutdown()
            throw error
        }
        try await client.shutdown()
    }

    private static func renew(_ fixture: Fixture, store: AWSCertificateStore, target: CertificatePublisherTests.Target) async throws -> String {
        let publisher = try CertificatePublisher(
            store: store, target: target, binding: CertificatePublisherTests.binding, roots: fixture.roots
        )
        return try await publisher.publish(fixture.new, authorization: .replacing(CertificatePublisherTests.original))
    }

    @Test
    func onlyADisagreementIsUnsettled() throws {
        let first = CertificatePublisherTests.original
        let second = CertificatePublisherTests.other
        let current = CertificateHistory.currentLabel
        let now = Date()
        let listed: [SecretsManager.SecretVersionsListEntry] = [.init(createdDate: now, versionId: first, versionStages: [current])]
        let differing: [[String: [String]]] = [[:], [second: [current]], [first: [current], second: [CertificateHistory.previousLabel]]]
        for described in differing {
            #expect(throws: Failure.unsettledHistory) { try CertificateHistory(versions: listed, described: described) }
        }
        #expect(throws: Failure.unsettledHistory) { try CertificateHistory(versions: [], described: [first: [current]]) }
        // Both reads agree in these cases, so waiting cannot help.
        #expect(throws: Failure.uncertainHistory) {
            try CertificateHistory(versions: [.init(createdDate: now, versionId: first)], described: [:])
        }
        #expect(throws: Failure.uncertainHistory) {
            try CertificateHistory(versions: [.init(versionId: first, versionStages: [current])], described: [first: [current]])
        }
        #expect(throws: Failure.uncertainHistory) {
            let conflicting = listed + [.init(createdDate: now, versionId: second, versionStages: [current])]
            return try CertificateHistory(versions: conflicting, described: [first: [current], second: [current]])
        }
        #expect(CertificatePublisherCommand.failureMessage(Failure.unsettledHistory) == "Certificate publication failed: unsettledHistory.")
    }
}


extension CertificatePublisherSettlingTests {
    @Test(arguments: Write.allCases, [
        Lag(description: .seconds(130)), Lag(listing: .seconds(130)), Lag(description: .seconds(130), listing: .seconds(40), value: .seconds(160))
    ])
    func renewalCompletesOnceTheReadsAgree(write: Write, lag: Lag) async throws {
        let fixture = try Fixture()
        let clock = ManualClock()
        let secrets = try EventualSecrets(fixture.old, clock: clock, lags: [write: lag])
        let target = CertificatePublisherTests.Target(CertificatePublisherTests.serving(fixture.old))
        try await Self.withStore(secrets, clock: clock) { store in
            let version = try await Self.renew(fixture, store: store, target: target)
            #expect(try await store.history().current == version)
            #expect(await target.state?.version == version)
        }
        #expect(await secrets.writes == ["stage", "promote", "clear"])
        #expect(await target.installs == 1)
        #expect(clock.elapsed >= .seconds(130))
        #expect(clock.elapsed <= .seconds(170))
    }

    /// Both reads agree on the state before the write, so only the acknowledged write shows that they are out of date.
    @Test(arguments: [Write.stage, .promotion, .clearing])
    func agreeingReadsThatLackAnAcknowledgedWriteAreNotUsed(write: Write) async throws {
        let fixture = try Fixture()
        let clock = ManualClock()
        let secrets = try EventualSecrets(fixture.old, clock: clock, lags: [write: Lag(description: .seconds(60), listing: .seconds(60))])
        let target = CertificatePublisherTests.Target(CertificatePublisherTests.serving(fixture.old))
        try await Self.withStore(secrets, clock: clock) { store in
            let version = try await Self.renew(fixture, store: store, target: target)
            #expect(await target.state?.version == version)
        }
        #expect(await secrets.writes == ["stage", "promote", "clear"])
        #expect(clock.elapsed == .seconds(60))
    }

    @Test(arguments: [Write.earlier, .stage, .promotion], [
        Lag(description: Lag.permanent), Lag(listing: Lag.permanent), Lag(description: .seconds(700), listing: .seconds(800))
    ])
    func permanentDisagreementEndsWithTheBudget(write: Write, lag: Lag) async throws {
        let fixture = try Fixture()
        let clock = ManualClock()
        let secrets = try EventualSecrets(fixture.old, clock: clock, lags: [write: lag])
        let target = CertificatePublisherTests.Target(CertificatePublisherTests.serving(fixture.old))
        try await Self.withStore(secrets, clock: clock) { store in
            await #expect(throws: Failure.unsettledHistory) { _ = try await Self.renew(fixture, store: store, target: target) }
        }
        #expect(await secrets.writes == Array(["stage", "promote"].prefix(write.rawValue)))
        #expect(await target.installs == 0)
        #expect(await target.state?.version == CertificatePublisherTests.original)
        #expect(clock.elapsed == CertificateSettlingBudget.limit)
    }

    @Test
    func allWaitsOfAProcessShareOneBudget() async throws {
        let fixture = try Fixture()
        let clock = ManualClock()
        let lag = Lag(description: .seconds(250))
        let secrets = try EventualSecrets(fixture.old, clock: clock, lags: [.stage: lag, .promotion: lag, .clearing: lag])
        let target = CertificatePublisherTests.Target(CertificatePublisherTests.serving(fixture.old))
        try await Self.withStore(secrets, clock: clock) { store in
            await #expect(throws: Failure.unsettledHistory) { _ = try await Self.renew(fixture, store: store, target: target) }
        }
        #expect(await secrets.writes == ["stage", "promote", "clear"])
        #expect(clock.elapsed == CertificateSettlingBudget.limit)
    }

    @Test
    func theNextProcessContinuesWithoutRepeatingAWrite() async throws {
        let fixture = try Fixture()
        let clock = ManualClock()
        let secrets = try EventualSecrets(fixture.old, clock: clock, lags: [.stage: Lag(description: .seconds(700))])
        let target = CertificatePublisherTests.Target(CertificatePublisherTests.serving(fixture.old))
        try await Self.withStore(secrets, clock: clock) { store in
            await #expect(throws: Failure.unsettledHistory) { _ = try await Self.renew(fixture, store: store, target: target) }
        }
        #expect(await secrets.writes == ["stage"])
        try await Self.withStore(secrets, clock: clock) { store in
            let version = try await Self.renew(fixture, store: store, target: target)
            #expect(await target.state?.version == version)
        }
        #expect(await secrets.writes == ["stage", "promote", "clear"])
    }

    @Test
    func registrationRevokedWhileWaitingStopsTheProcess() async throws {
        let fixture = try Fixture()
        let clock = ManualClock()
        let secrets = try EventualSecrets(
            fixture.old, clock: clock, lags: [.stage: Lag(description: Lag.permanent)], revocation: .seconds(60)
        )
        let target = CertificatePublisherTests.Target(CertificatePublisherTests.serving(fixture.old))
        try await Self.withStore(secrets, clock: clock) { store in
            await #expect(throws: Failure.conflict) { _ = try await Self.renew(fixture, store: store, target: target) }
            await #expect(throws: Failure.conflict) { _ = try await store.history() }
        }
        #expect(await secrets.writes == ["stage"])
        #expect(await target.installs == 0)
        #expect(clock.elapsed == .seconds(60))
    }
}
