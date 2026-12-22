//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Testing
@testable import TroveServer


struct S3ObjectStorageConfigurationTests {
    private let identity = [
        "S3_BUCKET": "study", "S3_REGION": "us-west-2", "S3_AUTH_MODE": "aws-web-identity",
        "AWS_ROLE_ARN": "test-role", "AWS_WEB_IDENTITY_TOKEN_FILE": "/test/token"
    ]

    private let staticEnvironment = [
        "S3_BUCKET": "study", "S3_REGION": "local", "S3_ENDPOINT": "https://storage.invalid",
        "S3_ACCESS_KEY": "fixture-id", "S3_SECRET_KEY": "fixture-key"
    ]

    @Test(arguments: ["S3_ENDPOINT", "S3_ACCESS_KEY", "S3_SECRET_KEY"])
    func staticModeRequiresNonemptyEndpointAndCredentials(key: String) {
        var environment = staticEnvironment
        environment["S3_AUTH_MODE"] = "static"
        environment.removeValue(forKey: key)
        #expect(throws: S3ObjectStorageConfiguration.Failure.self) {
            try S3ObjectStorageConfiguration(environment: environment)
        }
        environment[key] = ""
        #expect(throws: S3ObjectStorageConfiguration.Failure.self) {
            try S3ObjectStorageConfiguration(environment: environment)
        }
    }

    @Test(arguments: ["AWS_ROLE_ARN", "AWS_WEB_IDENTITY_TOKEN_FILE"])
    func webIdentityRequiresRoleAndTokenFile(key: String) {
        var environment = identity
        environment.removeValue(forKey: key)
        #expect(throws: S3ObjectStorageConfiguration.Failure.self) {
            try S3ObjectStorageConfiguration(environment: environment)
        }
    }

    @Test
    func acceptsManagedWebIdentity() throws {
        let configuration = try S3ObjectStorageConfiguration(environment: identity)
        #expect(configuration.bucket == "study")
        #expect(configuration.region == "us-west-2")
        guard case .awsWebIdentity = configuration.destination else {
            Issue.record("Expected web identity credentials")
            return
        }
    }

    @Test(arguments: [
        "AWS_ENDPOINT_URL", "AWS_ENDPOINT_URL_STS", "AWS_ENDPOINT_URL_S3",
        "S3_ENDPOINT", "S3_ACCESS_KEY", "S3_SECRET_KEY"
    ])
    func rejectsOverridesInWebIdentityMode(key: String) {
        var environment = identity
        environment[key] = ""
        #expect(throws: S3ObjectStorageConfiguration.Failure.self) {
            try S3ObjectStorageConfiguration(environment: environment)
        }
    }

    @Test(arguments: [
        ("S3_BUCKET", ""), ("S3_REGION", ""), ("S3_REGION", "invalid/region"),
        ("AWS_ROLE_ARN", ""), ("AWS_WEB_IDENTITY_TOKEN_FILE", "relative"), ("S3_AUTH_MODE", "other")
    ])
    func rejectsInvalidConfiguration(key: String, value: String) {
        var environment = identity
        environment[key] = value
        #expect(throws: S3ObjectStorageConfiguration.Failure.self) {
            try S3ObjectStorageConfiguration(environment: environment)
        }
    }

    @Test
    func defaultsToStaticCredentials() throws {
        let configuration = try S3ObjectStorageConfiguration(environment: staticEnvironment)
        guard case let .compatible(endpoint, accessKey, secret) = configuration.destination else {
            Issue.record("Expected static credentials")
            return
        }
        #expect(endpoint == "https://storage.invalid")
        #expect(accessKey == "fixture-id")
        #expect(secret == "fixture-key")
    }
}
