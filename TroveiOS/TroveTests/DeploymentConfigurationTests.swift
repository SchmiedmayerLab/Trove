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
    func hostnameSelectsTheProductionEndpoints(hostname: String) throws {
        let production = Config.Environment.production(try #require(Config.deploymentURL(hostname: hostname)))
        #expect(production.apiBaseURL.absoluteString == "https://\(hostname)/api/v0")
        #expect(production.keycloakIssuer.absoluteString == "https://\(hostname)/auth/realms/trove")
    }

    @Test(arguments: [
        nil, "", "$(TROVE_HOSTNAME)", "localhost", "http://study.example.org", "study.example.org/path",
        "study.example.org:8443", "user@study.example.org", "study.example.org\n"
    ])
    func otherValuesAreRejected(hostname: String?) {
        #expect(Config.deploymentURL(hostname: hostname) == nil)
    }

    @Test
    func builtAppNamesADeployment() {
        #expect(Config.deploymentURL(hostname: Bundle.main.object(forInfoDictionaryKey: "TroveHostname") as? String) != nil)
    }
}
