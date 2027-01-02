// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Crypto
import Foundation
import NIOCore
import NIOHTTP1
import SotoSecretsManager
import Synchronization
import Testing
@testable import TroveServer


extension CertificatePublisherSettlingTests {
    /// How long each kind of read still answers with the state before a write.
    struct Lag: Sendable {
        static let none = Lag()
        static let permanent = Duration.seconds(1_000_000)

        var description = Duration.zero
        var listing = Duration.zero
        var value = Duration.zero
    }

    /// The writes of a publication in their order.
    enum Write: String, CaseIterable, Sendable {
        /// The last write of an earlier process, before this one starts.
        case earlier
        case stage
        case promote
        case clear
    }

    enum Outcome: CaseIterable, Sendable {
        case acknowledged
        /// AWS applied the write, and the connection ended before its answer.
        case lost
        /// AWS applied the write and answered with an error of its own.
        case serverError
        /// The request never reached AWS, which the publisher cannot distinguish from a lost answer.
        case dropped
        case refused

        static let applied: [Self] = [.lost, .serverError]
        static let unanswered: [Self] = [.lost, .serverError, .dropped]
    }

    /// Why the reads were not usable, counted when a read answers.
    struct Waits: Equatable {
        var disagreeing = 0
        var agreeingButStale = 0
        var missingValue = 0
    }

    /// Time passes only while the publisher waits.
    final class ManualClock: Sendable {
        static let start = ContinuousClock.now

        private let time = Mutex(ManualClock.start)

        var now: ContinuousClock.Instant { time.withLock { $0 } }
        var elapsed: Duration { Self.start.duration(to: now) }

        func budget() -> CertificateSettlingBudget {
            .init(now: { self.now }, sleep: { duration in self.time.withLock { $0 += duration } })
        }
    }

    /// Secrets Manager with separately delayed reads. Every write that AWS receives applies at once.
    actor EventualSecrets: AWSHTTPClient {
        struct ConnectionEnded: Error {}

        struct Refusal: Error {
            let status: HTTPResponseStatus
            let code: String
        }

        struct Version: Equatable {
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
        let outcomes: [Write: Outcome]
        let revocation: Duration
        let bootstrap: String
        var states: [State]
        var requests: [Write] = []
        var waits = Waits()

        var versions: [String: Version] { states.last?.versions ?? [:] }

        /// Without an initial certificate the store is empty and registered for first use.
        init(
            _ initial: PublishedCertificate?,
            clock: ManualClock,
            lags: [Write: Lag] = [:],
            outcomes: [Write: Outcome] = [:],
            revocation: Duration = Lag.permanent
        ) throws {
            self.clock = clock
            self.lags = lags
            self.outcomes = outcomes
            self.revocation = revocation
            bootstrap = initial == nil ? "empty" : "ready"
            guard let initial else {
                states = [State(written: clock.now - Lag.permanent, lag: .none, versions: [:])]
                return
            }
            let current = Version(
                labels: [CertificateHistory.currentLabel], created: Date().timeIntervalSince1970 - 172_800, value: try initial.encoded()
            )
            // An obsolete candidate with the identity that the publisher derives, whose label the earlier process removed.
            let site = CertificatePublisherTests.site
            let predecessor = String(repeating: "c", count: 32)
            let input = [site.arn, site.hostname, predecessor, initial.chain].joined(separator: "\n")
            let retired = SHA256.hash(data: Data(input.utf8)).map { String(format: "%02x", $0) }.joined()
            let label = CertificateCandidate(version: retired, predecessor: predecessor).label
            var versions = [
                CertificatePublisherTests.original: current,
                retired: Version(labels: [label], created: current.created - 60, value: current.value)
            ]
            let before = State(written: clock.now - Lag.permanent, lag: .none, versions: versions)
            versions[retired]?.labels = []
            states = [before, State(written: clock.now, lag: lags[.earlier] ?? .none, versions: versions)]
        }

        private func versions(after lag: KeyPath<Lag, Duration>) -> [String: Version] {
            states.last { $0.written + $0.lag[keyPath: lag] <= clock.now }?.versions ?? [:]
        }

        private func write(_ write: Write, _ change: (inout [String: Version]) -> Void) throws {
            requests.append(write)
            let outcome = outcomes[write] ?? .acknowledged
            if outcome == .dropped {
                throw ConnectionEnded()
            }
            if outcome == .refused {
                throw Refusal(status: .badRequest, code: "InvalidParameterException")
            }
            var changed = versions
            change(&changed)
            if changed != versions {
                states.append(State(written: clock.now, lag: lags[write] ?? .none, versions: changed))
            }
            if outcome == .lost {
                throw ConnectionEnded()
            }
            if outcome == .serverError {
                throw Refusal(status: .internalServerError, code: "InternalServiceError")
            }
        }

        private func description() -> [String: Any] {
            let binding = CertificatePublisherTests.binding
            let tags = [
                "Environment": binding.site.environment, "Hostname": binding.site.hostname, "managed-by": "external-secrets",
                "ActiveGeneration": clock.elapsed < revocation ? binding.generation : "revoked", "ClusterUID": binding.clusterUID,
                "ServingSecretUID": binding.servingSecretUID, "ServingBootstrap": bootstrap,
                "BootstrapIntent": "registered:\(binding.generation):\(binding.clusterUID):\(binding.servingSecretUID):\(bootstrap)"
            ]
            return [
                "VersionIdsToStages": versions(after: \.description).mapValues(\.labels).filter { !$0.value.isEmpty },
                "Tags": tags.map { ["Key": $0.key, "Value": $0.value] }
            ]
        }

        private func listing() -> [String: Any] {
            // The publisher lists the versions directly after their description.
            let listed = versions(after: \.listing)
            let described = versions(after: \.description)
            if listed.mapValues(\.labels).filter({ !$0.value.isEmpty }) != described.mapValues(\.labels).filter({ !$0.value.isEmpty }) {
                waits.disagreeing += 1
            } else if listed != versions {
                waits.agreeingButStale += 1
            }
            let entries = listed.map { version, content in
                ["VersionId": version, "VersionStages": content.labels, "CreatedDate": content.created] as [String: Any]
            }
            return ["Versions": entries]
        }

        private func value(_ input: [String: Any]) throws -> [String: Any] {
            let version = try #require(input["VersionId"] as? String)
            let stage = try #require(input["VersionStage"] as? String)
            guard let content = versions(after: \.value)[version], content.labels.contains(stage) else {
                waits.missingValue += 1
                throw Refusal(status: .badRequest, code: "ResourceNotFoundException")
            }
            return ["VersionId": version, "VersionStages": content.labels, "SecretString": content.value]
        }

        private func put(_ input: [String: Any]) throws -> [String: Any] {
            let version = try #require(input["ClientRequestToken"] as? String)
            let labels = try #require(input["VersionStages"] as? [String])
            let value = try #require(input["SecretString"] as? String)
            // AWS ignores an identical request, and attaches AWSCURRENT to the first value.
            try write(.stage) { versions in
                if versions[version] == nil {
                    let first = versions.isEmpty ? [CertificateHistory.currentLabel] : []
                    versions[version] = Version(labels: labels + first, created: Date().timeIntervalSince1970, value: value)
                }
            }
            return ["VersionId": version, "VersionStages": labels]
        }

        private func move(_ input: [String: Any]) throws -> [String: Any] {
            let label = try #require(input["VersionStage"] as? String)
            let former = try #require(input["RemoveFromVersionId"] as? String)
            guard let version = input["MoveToVersionId"] as? String else {
                try write(.clear) { $0[former]?.labels.removeAll { $0 == label } }
                return [:]
            }
            try write(.promote) { versions in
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
                throw CertificatePublisher.Failure.unconfirmed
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
            } catch let refusal as Refusal {
                status = refusal.status
                response = ["__type": refusal.code, "Message": "A scripted answer."]
            }
            let bytes = try JSONSerialization.data(withJSONObject: response)
            return .init(
                status: status, headers: ["Content-Type": "application/x-amz-json-1.1"], body: .init(buffer: ByteBuffer(bytes: bytes))
            )
        }
    }
}
