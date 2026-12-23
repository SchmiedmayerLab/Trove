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
    /// Named by the infrastructure. `test_aws_certificate.py` compares it with the infrastructure's own name.
    private static let publisherRole = "trove-staging-certpub-f841fd506640ea64093e30d682f5f38e"
    private static let original = String(repeating: "a", count: 32)
    private static let other = String(repeating: "b", count: 32)

    @Test
    func exactWorkloadAndOwnership() throws {
        let environment = [
            "TROVE_ENVIRONMENT": Self.site.environment, "AWS_REGION": "us-west-2", "TROVE_TLS_HOSTNAME": Self.site.hostname,
            "AWS_ROLE_ARN": "arn:aws:iam::123456789012:role/\(Self.publisherRole)",
            "AWS_WEB_IDENTITY_TOKEN_FILE": "/projected/token"
        ]
        let identity = try AWSCertificateStore.Identity(arn: Self.site.arn, environment: environment)
        let caller = "arn:aws:sts::123456789012:assumed-role/\(Self.publisherRole)/session"
        try identity.checkCaller(.init(account: "123456789012", arn: caller))
        #expect(throws: CertificatePublisher.Failure.self) { try identity.checkCaller(.init(account: "123456789012", arn: caller + "/other")) }
        #expect(throws: CertificatePublisher.Failure.self) { try identity.checkCaller(.init(account: "123456789013", arn: caller)) }
        #expect(throws: CertificatePublisher.Failure.self) {
            try identity.check(arn: String(Self.site.arn.dropLast()) + "x", name: "tls-certificate")
        }
        for (key, value) in [
            "AWS_REGION": "us-east-1", "AWS_DEFAULT_REGION": "us-east-1", "TROVE_ENVIRONMENT": "tlsrehearsal",
            "AWS_ROLE_ARN": "arn:aws:iam::123456789012:role/trove-dev-certpub-0123456789abcdef0123456789abcdef",
            "AWS_ENDPOINT_URL": "https://invalid.example.org", "TROVE_TLS_HOSTNAME": "tlsrehearsal.example.org"
        ] {
            var changed = environment
            changed[key] = value
            #expect(throws: (any Error).self) { try AWSCertificateStore.Identity(arn: Self.site.arn, environment: changed) }
        }
        var differentAccount = environment
        differentAccount["AWS_ROLE_ARN"] = "arn:aws:iam::123456789013:role/trove-staging-certpub-0123456789abcdef0123456789abcdef"
        #expect(throws: (any Error).self) { try AWSCertificateStore.Identity(arn: Self.site.arn, environment: differentAccount) }
        for name in [
            "trove-staging-certificate-publisher", "trove-staging-certpub-", "trove-staging-certpub-0123456789abcdef",
            "trove-staging-certpub-0123456789ABCDEF0123456789ABCDEF", "path/trove-staging-certpub-0123456789abcdef0123456789abcdef"
        ] {
            var changed = environment
            changed["AWS_ROLE_ARN"] = "arn:aws:iam::123456789012:role/\(name)"
            #expect(throws: (any Error).self) { try AWSCertificateStore.Identity(arn: Self.site.arn, environment: changed) }
        }
        let otherRole = "arn:aws:sts::123456789012:assumed-role/trove-staging-certpub-fedcba9876543210fedcba9876543210/session"
        #expect(throws: CertificatePublisher.Failure.self) { try identity.checkCaller(.init(account: "123456789012", arn: otherRole)) }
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
    func exactIndependentServingRegistration() throws {
        let environment = [
            "TROVE_ENVIRONMENT": Self.site.environment, "AWS_REGION": "us-west-2", "TROVE_TLS_HOSTNAME": Self.site.hostname,
            "TROVE_TLS_SECRET_ARN": Self.site.arn, "TROVE_TLS_ACTIVE_GENERATION": "generation",
            "AWS_ROLE_ARN": "arn:aws:iam::123456789012:role/\(Self.publisherRole)",
            "AWS_WEB_IDENTITY_TOKEN_FILE": "/projected/token"
        ]
        let configuration = try CertificatePublisherCommand.Configuration(environment: environment)
        let tags: [SecretsManager.Tag] = [
            .init(key: "Environment", value: Self.site.environment), .init(key: "Hostname", value: Self.site.hostname),
            .init(key: "managed-by", value: "external-secrets"), .init(key: "ActiveGeneration", value: "generation"),
            .init(key: "ClusterUID", value: "cluster"), .init(key: "ServingSecretUID", value: "object"),
            .init(key: "ServingBootstrap", value: "empty"), .init(key: "BootstrapIntent", value: "registered:generation:cluster:object:empty")
        ]
        let valid = SecretsManager.DescribeSecretResponse(arn: Self.site.arn, name: "tls-certificate", tags: tags)
        let registration = try configuration.identity.registration(valid, generation: configuration.generation)
        #expect(registration.binding.generation == "generation")
        #expect(registration.binding.clusterUID == "cluster")
        #expect(registration.binding.servingSecretUID == "object")
        #expect(registration.authority.permitsEmpty)
        for key in ["ActiveGeneration", "ClusterUID", "ServingSecretUID", "ServingBootstrap", "BootstrapIntent"] {
            let missing = tags.filter { $0.key != key }
            #expect(throws: (any Error).self) {
                try configuration.identity.registration(.init(arn: Self.site.arn, name: "tls-certificate", tags: missing), generation: "generation")
            }
            let duplicate = tags + [.init(key: key, value: "wrong")]
            #expect(throws: (any Error).self) {
                try configuration.identity.registration(.init(arn: Self.site.arn, name: "tls-certificate", tags: duplicate), generation: "generation")
            }
        }
        #expect(throws: CertificatePublisher.Failure.conflict) {
            try configuration.identity.registration(valid, generation: "stale")
        }
        let invalid = tags.filter { $0.key != "ServingBootstrap" } + [.init(key: "ServingBootstrap", value: "yes")]
        #expect(throws: CertificatePublisher.Failure.conflict) {
            try configuration.identity.registration(.init(arn: Self.site.arn, name: "tls-certificate", tags: invalid), generation: "generation")
        }
        let unconfirmedReady = tags.filter { $0.key != "ServingBootstrap" } + [.init(key: "ServingBootstrap", value: "ready")]
        let extraTag = tags + [.init(key: "Unexpected", value: "extra")]
        for rejected in [unconfirmedReady, extraTag] {
            #expect(throws: (any Error).self) {
                try configuration.identity.registration(.init(arn: Self.site.arn, name: "tls-certificate", tags: rejected), generation: "generation")
            }
        }
        let confirmedReady = unconfirmedReady.filter { $0.key != "BootstrapIntent" } + [
            .init(key: "BootstrapIntent", value: "registered:generation:cluster:object:ready")
        ]
        let ready = try configuration.identity.registration(
            .init(arn: Self.site.arn, name: "tls-certificate", tags: confirmedReady), generation: "generation"
        )
        #expect(!ready.authority.permitsEmpty)
    }

    @Test
    func dispatchAndMissingConfigurationFailClosed() throws {
        #expect(try CertificatePublisherCommand.dispatch(["serve", "--env", "production"]) == .application)
        #expect(try CertificatePublisherCommand.dispatch(["publish-certificate", "--first-use"]) == .publisher(["--first-use"]))
        for arguments in [
            ["serve", "publish-certificate"], ["--env", "production", "publish-certificate"], ["publish-certificate", "publish-certificate"]
        ] {
            #expect(throws: CertificatePublisher.Failure.self) { try CertificatePublisherCommand.dispatch(arguments) }
        }
        #expect(try CertificatePublisherCommand.mode(arguments: []) == .automatic)
        #expect(try CertificatePublisherCommand.mode(arguments: ["--first-use"]) == .publication(.firstUse))
        #expect(try CertificatePublisherCommand.mode(arguments: ["--restore", Self.original]) == .restore(Self.original))
        for arguments in [["--replacing"], ["--replacing", ""], ["--first-use", Self.original], ["--restore"]] {
            #expect(throws: CertificatePublisher.Failure.self) { try CertificatePublisherCommand.mode(arguments: arguments) }
        }
        #expect(throws: CertificatePublisher.Failure.invalidConfiguration) {
            _ = try CertificatePublisherCommand.Configuration(environment: [:])
        }
    }

    @Test
    func failureMessageNamesOnlyThePublishersOwnFailure() {
        struct ServiceError: Error, CustomStringConvertible {
            let description = "private"
        }
        #expect(CertificatePublisherCommand.failureMessage(CertificatePublisher.Failure.uncertainHistory)
            == "Certificate publication failed: uncertainHistory.")
        #expect(CertificatePublisherCommand.failureMessage(ServiceError()) == "Certificate publication failed.")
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
