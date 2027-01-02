//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import Testing
@testable import Trove


@Suite
struct DeploymentConfigurationTests {
    private static let overrides = [
        "TROVE_API_BASE_URL": "http://127.0.0.1:9000/api/v0",
        "TROVE_KEYCLOAK_ISSUER": "http://127.0.0.1:9001/realms/trove"
    ]

    @Test(arguments: ["study.example.org", "trove.example.com"])
    func releaseUsesTheEndpointsOfTheHostname(hostname: String) {
        let release = Config.selectEnvironment(release: true, hostname: hostname, launchEnvironment: Self.overrides)
        #expect(release.apiBaseURL.absoluteString == "https://\(hostname)/api/v0")
        #expect(release.keycloakIssuer.absoluteString == "https://\(hostname)/auth/realms/trove")
    }

    @Test
    func debugUsesTheLocalStackOrItsOverrides() {
        let debug = Config.selectEnvironment(release: false, hostname: "study.example.org", launchEnvironment: [:])
        #expect(debug.apiBaseURL.absoluteString == "http://localhost:8080/api/v0")
        #expect(debug.keycloakIssuer.absoluteString == "http://localhost:8180/realms/trove")
        let overridden = Config.selectEnvironment(release: false, hostname: "study.example.org", launchEnvironment: Self.overrides)
        #expect(overridden.apiBaseURL.absoluteString == Self.overrides["TROVE_API_BASE_URL"])
        #expect(overridden.keycloakIssuer.absoluteString == Self.overrides["TROVE_KEYCLOAK_ISSUER"])
    }

    /// The expected endpoints come from the build configuration of the test itself, not from `Config`.
    @Test
    func appUsesTheEndpointsOfItsBuildConfiguration() throws {
        #if DEBUG
        let api = "http://localhost:8080/api/v0"
        let issuer = "http://localhost:8180/realms/trove"
        #else
        let hostname = try #require(Bundle.main.object(forInfoDictionaryKey: "TroveHostname") as? String)
        let api = "https://\(hostname)/api/v0"
        let issuer = "https://\(hostname)/auth/realms/trove"
        #endif
        #expect(Config.apiBaseURL.absoluteString == api)
        #expect(Config.keycloakIssuer.absoluteString == issuer)
    }

    @Test(arguments: [
        nil, "", "$(TROVE_HOSTNAME)", "localhost", "http://study.example.org", "study.example.org/path",
        "study.example.org:8443", "user@study.example.org", "study.example.org\n",
        "-study.example.org", "study-.example.org", "study.-example.org", "\(String(repeating: "a", count: 64)).example.org",
        Array(repeating: String(repeating: "a", count: 63), count: 4).joined(separator: ".") + ".org",
        "127.0.0.1", "10.0.0.8", "study.example.123", "127.0.0.0x1", "study.a1"
    ])
    func otherValuesAreRejected(hostname: String?) {
        #expect(Config.deploymentURL(hostname: hostname) == nil)
    }

    @Test
    func builtAppNamesADeployment() {
        #expect(Config.deploymentURL(hostname: Bundle.main.object(forInfoDictionaryKey: "TroveHostname") as? String) != nil)
    }
}
