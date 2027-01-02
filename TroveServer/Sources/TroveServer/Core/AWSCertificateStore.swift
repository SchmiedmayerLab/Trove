// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import SotoSecretsManager
import SotoSTS
import Synchronization


struct AWSCertificateStore: CertificatePublicationStore {
    typealias Failure = CertificatePublisher.Failure

    struct Identity: Sendable {
        let site: CertificatePublicationSite
        let secret: ManagedCredentialVault.AWSSecret

        /// `trove-<environment>-certpub-<digest>`: the digest names the publisher generation and the cluster's issuer.
        let roleName: String

        init(arn: String, environment: [String: String]) throws {
            let parts = arn.split(separator: ":", omittingEmptySubsequences: false)
            guard parts.count == 7, parts[1] == "aws", environment["AWS_REGION"] == String(parts[3]),
                  environment["AWS_DEFAULT_REGION"].map({ $0 == parts[3] }) ?? true,
                  let deployment = environment["TROVE_ENVIRONMENT"], deployment != "tlsrehearsal",
                  (2...16).contains(deployment.utf8.count), deployment.first?.isLetter == true,
                  deployment.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) }),
                  let hostname = environment["TROVE_TLS_HOSTNAME"], CertificatePublicationSite.validHostname(hostname) else {
                throw Failure.invalidConfiguration
            }
            let secret = try ManagedCredentialVault.AWSSecret(region: String(parts[3]), name: "tls-certificate", environment: environment)
            let rolePath = "arn:aws:iam::\(secret.accountID):role/"
            let rolePrefix = "trove-\(deployment)-certpub-"
            guard secret.ownsARN(arn), let role = environment["AWS_ROLE_ARN"], role.hasPrefix(rolePath + rolePrefix) else {
                throw Failure.invalidConfiguration
            }
            let digest = role.dropFirst(rolePath.count + rolePrefix.count)
            guard digest.utf8.count == 32, digest.utf8.allSatisfy({ (97...102).contains($0) || (48...57).contains($0) }) else {
                throw Failure.invalidConfiguration
            }
            self.roleName = rolePrefix + digest
            self.site = .init(arn: arn, environment: deployment, hostname: hostname)
            self.secret = secret
        }

        func check(arn: String?, name: String?) throws {
            guard arn == site.arn, name == secret.name else { throw Failure.uncertainHistory }
        }

        func checkCaller(_ response: STS.GetCallerIdentityResponse) throws {
            let prefix = "arn:aws:sts::\(secret.accountID):assumed-role/\(roleName)/"
            guard response.account == secret.accountID, let arn = response.arn, arn.hasPrefix(prefix) else {
                throw Failure.invalidConfiguration
            }
            let session = arn.dropFirst(prefix.count)
            guard !session.isEmpty, !session.contains("/") else { throw Failure.invalidConfiguration }
        }

        func checkMetadata(_ description: SecretsManager.DescribeSecretResponse) throws {
            try check(arn: description.arn, name: description.name)
            guard description.deletedDate == nil, description.rotationEnabled != true, let tags = description.tags else {
                throw Failure.uncertainHistory
            }
            // Hostname is independently recorded by the operator on the retained store, including before first use.
            for (key, expected) in ["Environment": site.environment, "managed-by": "external-secrets", "Hostname": site.hostname] {
                let matches = tags.filter { $0.key == key }
                guard matches.count == 1, matches.first?.value == expected else { throw Failure.uncertainHistory }
            }
        }

        func registration(_ description: SecretsManager.DescribeSecretResponse, generation: String) throws -> CertificateServingRegistration {
            try checkMetadata(description)
            guard CertificateServingRegistration.validIdentifier(generation), let tags = description.tags, tags.count == 8 else {
                throw Failure.invalidConfiguration
            }
            func uniqueTag(_ name: String) throws -> String {
                let matches = tags.filter { $0.key == name }
                guard matches.count == 1, let value = matches.first?.value, CertificateServingRegistration.validIdentifier(value) else {
                    throw Failure.uncertainHistory
                }
                return value
            }
            guard try uniqueTag("ActiveGeneration") == generation,
                  let bootstrap = CertificateServingRegistration.Bootstrap(rawValue: try uniqueTag("ServingBootstrap")) else {
                throw Failure.conflict
            }
            let binding = try CertificateServingBinding(
                site: site,
                generation: generation,
                clusterUID: uniqueTag("ClusterUID"),
                servingSecretUID: uniqueTag("ServingSecretUID"),
                namespace: "trove",
                secretName: "trove-main-tls-secret"
            )
            let intent = "registered:\(binding.generation):\(binding.clusterUID):\(binding.servingSecretUID):\(bootstrap.rawValue)"
            let intents = tags.filter { $0.key == "BootstrapIntent" }
            guard intents.count == 1, intents.first?.value == intent else { throw Failure.uncertainHistory }
            return .init(binding: binding, bootstrap: bootstrap)
        }
    }

    /// Once this process observes invalid registration, its store can never become active again.
    private final class RegistrationFence: Sendable {
        private let revoked = Mutex(false)

        func requireActive() throws {
            guard !revoked.withLock({ $0 }) else { throw Failure.conflict }
        }

        func revoke() {
            revoked.withLock { $0 = true }
        }
    }

    /// What this process changed or may have changed. Every Secrets Manager read is eventually consistent, so a listing and a
    /// description that agree can both be older than a write. A history without the effect of every write is never returned.
    private final class SubmittedWrites: Sendable {
        private let effects = Mutex<[@Sendable (CertificateHistory) -> Bool]>([])

        func record(_ effect: @escaping @Sendable (CertificateHistory) -> Bool) {
            effects.withLock { $0.append(effect) }
        }

        func areVisible(in history: CertificateHistory) -> Bool {
            effects.withLock { $0 }.allSatisfy { $0(history) }
        }
    }

    private let identity: Identity
    private let service: SecretsManager
    private let expectedRegistration: CertificateServingRegistration
    private let settling: CertificateSettlingBudget
    private let fence = RegistrationFence()
    private let writes = SubmittedWrites()

    var site: CertificatePublicationSite { identity.site }
    var binding: CertificateServingBinding { expectedRegistration.binding }

    private init(
        identity: Identity, service: SecretsManager, registration: CertificateServingRegistration, settling: CertificateSettlingBudget
    ) {
        self.identity = identity
        self.service = service
        self.expectedRegistration = registration
        self.settling = settling
    }

    /// The initial metadata read pins the complete independent registration for this worker, including bootstrap mode.
    static func connect(
        identity: Identity, service: SecretsManager, generation: String, settling: CertificateSettlingBudget = .init()
    ) async throws -> Self {
        guard service.endpoint + "/" == identity.secret.endpoint.absoluteString else { throw Failure.invalidConfiguration }
        let description = try await service.describeSecret(.init(secretId: identity.site.arn))
        let registered = try identity.registration(description, generation: generation)
        return Self(identity: identity, service: service, registration: registered, settling: settling)
    }

    func registration() async throws -> CertificateServingRegistration {
        let description = try await describe()
        return try checkRegistration(description)
    }

    private func describe() async throws -> SecretsManager.DescribeSecretResponse {
        try fence.requireActive()
        return try await service.describeSecret(.init(secretId: site.arn))
    }

    private func checkRegistration(_ description: SecretsManager.DescribeSecretResponse) throws -> CertificateServingRegistration {
        do {
            let registered = try identity.registration(description, generation: binding.generation)
            guard registered == expectedRegistration else { throw Failure.conflict }
            try fence.requireActive()
            return registered
        } catch {
            fence.revoke()
            throw Failure.conflict
        }
    }

    /// Read again while the versions have not settled. Every attempt repeats all checks, and only these reads are repeated.
    func history() async throws -> CertificateHistory {
        while true {
            do {
                let history = try await readHistory()
                guard writes.areVisible(in: history) else { throw Failure.unsettledHistory }
                return history
            } catch Failure.unsettledHistory {
                try await settling.pause()
            }
        }
    }

    private func readHistory() async throws -> CertificateHistory {
        let description = try await describe()
        _ = try checkRegistration(description)
        let listing = try await service.listSecretVersionIds(.init(includeDeprecated: true, maxResults: 100, secretId: site.arn))
        try fence.requireActive()
        try identity.check(arn: listing.arn, name: listing.name)
        guard listing.nextToken == nil, let versions = listing.versions else { throw Failure.uncertainHistory }
        return try CertificateHistory(versions: versions, described: description.versionIdsToStages ?? [:])
    }

    func read(version: String, stage: String) async throws -> PublishedCertificate {
        let result = try await readValue(version: version, stage: stage)
        try fence.requireActive()
        try identity.check(arn: result.arn, name: result.name)
        guard result.versionId == version, result.versionStages?.contains(stage) == true, result.secretBinary == nil,
              let value = result.secretString, value.utf8.count <= 65_536 else { throw Failure.unconfirmed }
        return try PublishedCertificate.decode(value)
    }

    /// A version whose label the history already shows can still be missing in this read.
    private func readValue(version: String, stage: String) async throws -> SecretsManager.GetSecretValueResponse {
        while true {
            _ = try await registration()
            try fence.requireActive()
            do {
                return try await service.getSecretValue(.init(secretId: site.arn, versionId: version, versionStage: stage))
            } catch let error as SecretsManagerErrorType where error == .resourceNotFoundException {
                try await settling.pause()
            }
        }
    }

    /// Submit one write and expect its effect in every later history. Without a definite answer the write may have been applied,
    /// so the result is nil and the next history waits for the effect. A refusal by AWS or by this process changes nothing.
    private func submit<Response>(
        expecting effect: @escaping @Sendable (CertificateHistory) -> Bool, _ request: () async throws -> Response
    ) async throws -> Response? {
        do {
            let response = try await request()
            writes.record(effect)
            return response
        } catch let error as CancellationError {
            throw error
        } catch let failure as Failure where failure != .unconfirmed {
            throw failure
        } catch let error as any AWSErrorType where (400...499).contains(error.context?.responseCode.code ?? 0) {
            throw error
        } catch {
            // Includes `unconfirmed` of the transport, which can end an exchange after AWS received the request.
            try Task.checkCancellation()
            writes.record(effect)
            return nil
        }
    }

    func stage(_ pair: PublishedCertificate, candidate: CertificateCandidate) async throws {
        let version = candidate.version
        let label = candidate.label
        let encoded = try pair.encoded()
        let registered = try await registration()
        guard candidate.predecessor != nil || registered.bootstrap == .empty else { throw Failure.conflict }
        try fence.requireActive()
        let request = SecretsManager.PutSecretValueRequest(
            clientRequestToken: version, secretId: site.arn, secretString: encoded, versionStages: [label]
        )
        let response = try await submit(expecting: { $0.versions.contains(version) }) { try await service.putSecretValue(request) }
        guard let result = response else {
            return
        }
        try fence.requireActive()
        try identity.check(arn: result.arn, name: result.name)
        guard result.versionId == version, let labels = result.versionStages,
              labels.contains(label) || (candidate.predecessor == nil && labels.contains(CertificateHistory.currentLabel)) else {
            throw Failure.unconfirmed
        }
    }

    func promote(version: String, replacing predecessor: String) async throws {
        // AWS requires RemoveFromVersionId if the stage is attached to a different version. If absent,
        // it can attach the label without a predecessor. Renewal thus requires intact labels and the site writer contract.
        // Readback is required even when AWS acknowledges the request or already has the requested label.
        _ = try await registration()
        try fence.requireActive()
        let request = SecretsManager.UpdateSecretVersionStageRequest(
            moveToVersionId: version, removeFromVersionId: predecessor, secretId: site.arn, versionStage: CertificateHistory.currentLabel
        )
        let response = try await submit(expecting: { $0.current != predecessor }) { try await service.updateSecretVersionStage(request) }
        guard let result = response else {
            return
        }
        try fence.requireActive()
        try identity.check(arn: result.arn, name: result.name)
    }

    func clearCandidate(_ candidate: CertificateCandidate) async throws {
        // This removes only the candidate label and conditions removal on its exact immutable version.
        _ = try await registration()
        try fence.requireActive()
        let request = SecretsManager.UpdateSecretVersionStageRequest(
            removeFromVersionId: candidate.version, secretId: site.arn, versionStage: candidate.label
        )
        let response = try await submit(expecting: { !$0.candidates.contains(candidate) }) {
            try await service.updateSecretVersionStage(request)
        }
        guard let result = response else {
            return
        }
        try fence.requireActive()
        try identity.check(arn: result.arn, name: result.name)
    }
}


extension CertificateHistory {
    /// A listing and a description that differ throw `unsettledHistory`. Whatever else is wrong with them is final.
    init(versions: [SecretsManager.SecretVersionsListEntry], described: [String: [String]]) throws {
        guard Self.stages(versions) == described.mapValues({ $0.sorted() }).filter({ !$0.value.isEmpty }) else {
            throw CertificatePublisher.Failure.unsettledHistory
        }
        var labels: [String: String] = [:]
        var created: [String: Date] = [:]
        var candidates: Set<CertificateCandidate> = []
        var candidateVersions: Set<String> = []
        for entry in versions {
            guard let version = entry.versionId, Self.validVersion(version),
                  let date = entry.createdDate, date.timeIntervalSinceReferenceDate.isFinite,
                  created.updateValue(date, forKey: version) == nil else {
                throw CertificatePublisher.Failure.uncertainHistory
            }
            for label in entry.versionStages ?? [] {
                guard labels.updateValue(version, forKey: label) == nil else { throw CertificatePublisher.Failure.uncertainHistory }
                if label != Self.currentLabel && label != Self.previousLabel {
                    let candidate = try CertificateCandidate(label: label, version: version)
                    guard candidateVersions.insert(version).inserted else { throw CertificatePublisher.Failure.uncertainHistory }
                    candidates.insert(candidate)
                }
            }
        }
        guard described.keys.allSatisfy({ created[$0] != nil }) else { throw CertificatePublisher.Failure.uncertainHistory }

        current = labels[Self.currentLabel]
        previous = labels[Self.previousLabel]
        self.candidates = candidates
        creationDates = created
        try checkOrdering()
    }

    /// The labels of the listed versions, without the versions that carry none.
    private static func stages(_ versions: [SecretsManager.SecretVersionsListEntry]) -> [String: [String]] {
        var stages: [String: [String]] = [:]
        for entry in versions {
            if let version = entry.versionId, let labels = entry.versionStages, !labels.isEmpty {
                stages[version, default: []] += labels
            }
        }
        return stages.mapValues { $0.sorted() }
    }

    private func checkOrdering() throws {
        if let current, let currentDate = creationDates[current] {
            guard previous != current, previous.flatMap({ creationDates[$0] }).map({ $0 <= currentDate }) ?? true else {
                throw CertificatePublisher.Failure.uncertainHistory
            }
            // A retired losing candidate becomes an unlabeled immutable version, which may have a later
            // creation timestamp than the winner. It is ineligible for publication without its candidate label.
        } else {
            // Loss of AWSCURRENT on a nonempty history never authorizes first use, even after candidate retirement.
            guard previous == nil, versions.isEmpty, candidates.isEmpty else { throw CertificatePublisher.Failure.uncertainHistory }
        }
    }
}
