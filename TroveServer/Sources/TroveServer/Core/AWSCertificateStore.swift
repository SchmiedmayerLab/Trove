// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import SotoSecretsManager
import SotoSTS


struct AWSCertificateStore: CertificatePublicationStore {
    typealias Failure = CertificatePublisher.Failure

    struct Identity: Sendable {
        let site: CertificatePublicationSite
        let secret: ManagedCredentialVault.AWSSecret

        var roleName: String { "trove-\(site.environment)-certificate-publisher" }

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
            guard secret.ownsARN(arn),
                  environment["AWS_ROLE_ARN"] == "arn:aws:iam::\(secret.accountID):role/trove-\(deployment)-certificate-publisher" else {
                throw Failure.invalidConfiguration
            }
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
    }

    let identity: Identity
    let service: SecretsManager

    var site: CertificatePublicationSite { identity.site }

    func history() async throws -> CertificateHistory {
        let description = try await service.describeSecret(.init(secretId: site.arn))
        try identity.checkMetadata(description)
        let listing = try await service.listSecretVersionIds(.init(includeDeprecated: true, maxResults: 100, secretId: site.arn))
        try identity.check(arn: listing.arn, name: listing.name)
        guard listing.nextToken == nil, let versions = listing.versions else { throw Failure.uncertainHistory }
        return try CertificateHistory(versions: versions, described: description.versionIdsToStages ?? [:])
    }

    func read(version: String, stage: String) async throws -> PublishedCertificate {
        let result = try await service.getSecretValue(.init(secretId: site.arn, versionId: version, versionStage: stage))
        try identity.check(arn: result.arn, name: result.name)
        guard result.versionId == version, result.versionStages?.contains(stage) == true, result.secretBinary == nil,
              let value = result.secretString, value.utf8.count <= 65_536 else { throw Failure.unconfirmed }
        return try PublishedCertificate.decode(value)
    }

    func stage(_ pair: PublishedCertificate, candidate: CertificateCandidate) async throws {
        let version = candidate.version
        let label = candidate.label
        let result = try await service.putSecretValue(.init(
            clientRequestToken: version, secretId: site.arn, secretString: pair.encoded(), versionStages: [label]
        ))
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
        let result = try await service.updateSecretVersionStage(.init(
            moveToVersionId: version, removeFromVersionId: predecessor, secretId: site.arn, versionStage: CertificateHistory.currentLabel
        ))
        try identity.check(arn: result.arn, name: result.name)
    }

    func clearCandidate(_ candidate: CertificateCandidate) async throws {
        // This removes only the candidate label and conditions removal on its exact immutable version.
        let result = try await service.updateSecretVersionStage(.init(
            removeFromVersionId: candidate.version, secretId: site.arn, versionStage: candidate.label
        ))
        try identity.check(arn: result.arn, name: result.name)
    }
}


extension CertificateHistory {
    init(versions: [SecretsManager.SecretVersionsListEntry], described: [String: [String]]) throws {
        var labels: [String: String] = [:]
        var created: [String: Date] = [:]
        var candidates: Set<CertificateCandidate> = []
        var candidateVersions: Set<String> = []
        for entry in versions {
            guard let version = entry.versionId, Self.validVersion(version),
                  let date = entry.createdDate, date.timeIntervalSinceReferenceDate.isFinite,
                  created.updateValue(date, forKey: version) == nil,
                  (entry.versionStages ?? []).sorted() == (described[version] ?? []).sorted() else {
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
