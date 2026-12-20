// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import SotoSecretsManager
import Testing
@testable import TroveServer


struct CertificatePublisherIdentityTests {
    private static let site = CertificatePublicationSite(
        arn: "arn:aws:secretsmanager:us-west-2:123456789012:secret:tls-certificate-AbC123",
        environment: "staging",
        hostname: "test.example.org"
    )
    private static let original = String(repeating: "a", count: 32)
    private static let other = String(repeating: "b", count: 32)

    @Test
    func exactWorkloadAndOwnership() throws {
        let environment = [
            "TROVE_ENVIRONMENT": Self.site.environment, "AWS_REGION": "us-west-2", "TROVE_TLS_HOSTNAME": Self.site.hostname,
            "AWS_ROLE_ARN": "arn:aws:iam::123456789012:role/trove-staging-certificate-publisher", "AWS_WEB_IDENTITY_TOKEN_FILE": "/projected/token"
        ]
        let identity = try AWSCertificateStore.Identity(arn: Self.site.arn, environment: environment)
        let caller = "arn:aws:sts::123456789012:assumed-role/trove-staging-certificate-publisher/session"
        try identity.checkCaller(.init(account: "123456789012", arn: caller))
        #expect(throws: CertificatePublisher.Failure.self) { try identity.checkCaller(.init(account: "123456789012", arn: caller + "/other")) }
        #expect(throws: CertificatePublisher.Failure.self) { try identity.checkCaller(.init(account: "123456789013", arn: caller)) }
        #expect(throws: CertificatePublisher.Failure.self) {
            try identity.check(arn: String(Self.site.arn.dropLast()) + "x", name: "tls-certificate")
        }
        for (key, value) in [
            "AWS_REGION": "us-east-1", "AWS_DEFAULT_REGION": "us-east-1", "TROVE_ENVIRONMENT": "tlsrehearsal",
            "AWS_ROLE_ARN": "arn:aws:iam::123456789012:role/trove-dev-certificate-publisher",
            "AWS_ENDPOINT_URL": "https://invalid.example.org", "TROVE_TLS_HOSTNAME": "tlsrehearsal.example.org"
        ] {
            var changed = environment
            changed[key] = value
            #expect(throws: (any Error).self) { try AWSCertificateStore.Identity(arn: Self.site.arn, environment: changed) }
        }
        var differentAccount = environment
        differentAccount["AWS_ROLE_ARN"] = "arn:aws:iam::123456789013:role/trove-staging-certificate-publisher"
        #expect(throws: (any Error).self) { try AWSCertificateStore.Identity(arn: Self.site.arn, environment: differentAccount) }
        let tags: [SecretsManager.Tag] = [
            .init(key: "Environment", value: Self.site.environment), .init(key: "managed-by", value: "external-secrets"),
            .init(key: "Hostname", value: Self.site.hostname)
        ]
        try identity.checkMetadata(.init(arn: Self.site.arn, name: "tls-certificate", tags: tags))
        let wrongHost = Array(tags.dropLast()) + [.init(key: "Hostname", value: "wrong.example.org")]
        for invalid in [Array(tags.dropLast()), wrongHost, tags + [.init(key: "Hostname", value: "wrong.example.org")]] {
            #expect(throws: CertificatePublisher.Failure.self) {
                try identity.checkMetadata(.init(arn: Self.site.arn, name: "tls-certificate", tags: invalid))
            }
        }
    }

    @Test
    func dispatchAndMissingAdapterFailClosed() async throws {
        #expect(try CertificatePublisherCommand.dispatch(["serve", "--env", "production"]) == .application)
        #expect(try CertificatePublisherCommand.dispatch(["publish-certificate", "--first-use"]) == .publisher(["--first-use"]))
        for arguments in [
            ["serve", "publish-certificate"], ["--env", "production", "publish-certificate"], ["publish-certificate", "publish-certificate"]
        ] {
            #expect(throws: CertificatePublisher.Failure.self) { try CertificatePublisherCommand.dispatch(arguments) }
        }
        for arguments in [[], ["--replacing"], ["--replacing", ""], ["--first-use", Self.original]] {
            #expect(throws: CertificatePublisher.Failure.self) { try CertificatePublisherCommand.authorization(arguments: arguments) }
        }
        await #expect(throws: CertificatePublisher.Failure.missingServingAdapter) {
            try await CertificatePublisherCommand.run(arguments: ["--first-use"])
        }
    }

    @Test
    func rejectsLostOrConflictingHistory() throws {
        let now = Date()
        let current = CertificateHistory.currentLabel
        let previous = CertificateHistory.previousLabel
        let first = Self.original
        let second = Self.other
        #expect(throws: CertificatePublisher.Failure.self) {
            try CertificateHistory(versions: [.init(createdDate: now, versionId: first)], described: [:])
        }
        #expect(throws: CertificatePublisher.Failure.self) {
            try CertificateHistory(versions: [.init(createdDate: now, versionId: first, versionStages: [current])], described: [:])
        }
        for label in [current, previous, CertificateCandidate(version: first, predecessor: second).label, "TROVECANDIDATE"] {
            #expect(throws: CertificatePublisher.Failure.self) {
                try CertificateHistory(versions: [
                    .init(createdDate: now, versionId: first, versionStages: [current]),
                    .init(createdDate: now.addingTimeInterval(10), versionId: second, versionStages: [label])
                ], described: [first: [current], second: [label]])
            }
        }
        let staged = CertificateCandidate(version: second, predecessor: first).label
        #expect(throws: CertificatePublisher.Failure.self) {
            try CertificateHistory(versions: [.init(createdDate: now, versionId: second, versionStages: [staged])], described: [second: [staged]])
        }
        let history = try CertificateHistory(versions: [
            .init(createdDate: now, versionId: first, versionStages: [current]),
            .init(createdDate: now.addingTimeInterval(10), versionId: second, versionStages: [staged])
        ], described: [first: [current], second: [staged]])
        #expect(history.current == first)
        #expect(history.candidates == [CertificateCandidate(version: second, predecessor: first)])
        let retired = try CertificateHistory(versions: [
            .init(createdDate: now, versionId: first, versionStages: [current]),
            .init(createdDate: now.addingTimeInterval(10), versionId: second)
        ], described: [first: [current]])
        #expect(retired.current == first)
        #expect(retired.versions == [first, second])
        #expect(retired.candidates.isEmpty)
    }
}
