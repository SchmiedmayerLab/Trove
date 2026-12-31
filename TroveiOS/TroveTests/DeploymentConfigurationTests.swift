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
    @Test(arguments: ["study.example.org", "trove.example.com"])
    func releaseUsesTheEndpointsOfTheHostname(hostname: String) {
        let release = Config.selectEnvironment(release: true, hostname: hostname)
        #expect(release.apiBaseURL.absoluteString == "https://\(hostname)/api/v0")
        #expect(release.keycloakIssuer.absoluteString == "https://\(hostname)/auth/realms/trove")
    }

    @Test
    func debugUsesTheLocalStack() {
        let debug = Config.selectEnvironment(release: false, hostname: "study.example.org")
        #expect(debug.apiBaseURL.absoluteString == "http://localhost:8080/api/v0")
        #expect(debug.keycloakIssuer.absoluteString == "http://localhost:8180/realms/trove")
    }

    @Test
    func appUsesTheEnvironmentOfItsConfiguration() {
        let hostname = Bundle.main.object(forInfoDictionaryKey: "TroveHostname") as? String
        let expected = Config.selectEnvironment(release: Config.isRelease, hostname: hostname)
        #expect(Config.environment.apiBaseURL == expected.apiBaseURL)
        #expect(Config.environment.keycloakIssuer == expected.keycloakIssuer)
    }

    @Test(arguments: [
        nil, "", "$(TROVE_HOSTNAME)", "localhost", "http://study.example.org", "study.example.org/path",
        "study.example.org:8443", "user@study.example.org", "study.example.org\n",
        "-study.example.org", "study-.example.org", "study.-example.org", "\(String(repeating: "a", count: 64)).example.org",
        Array(repeating: String(repeating: "a", count: 63), count: 4).joined(separator: ".") + ".org"
    ])
    func otherValuesAreRejected(hostname: String?) {
        #expect(Config.deploymentURL(hostname: hostname) == nil)
    }

    @Test
    func builtAppNamesADeployment() {
        #expect(Config.deploymentURL(hostname: Bundle.main.object(forInfoDictionaryKey: "TroveHostname") as? String) != nil)
    }
}
