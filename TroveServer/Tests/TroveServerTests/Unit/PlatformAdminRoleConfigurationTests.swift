//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Testing
@testable import TroveServer


struct PlatformAdminRoleConfigurationTests {
    private static func configuration(platformAdminRole: String?) -> KeycloakConfiguration {
        .init(
            researcherRealm: "trove-researchers",
            researcherIssuer: TestApp.researcherIssuer,
            participantRealm: "trove",
            participantIssuer: TestApp.participantIssuer,
            apiAudience: TestApp.apiAudience,
            url: "http://127.0.0.1:8180",
            clientId: "trove-server",
            clientSecret: "synthetic-client-secret",
            participantRole: TestApp.participantRole,
            platformAdminRole: platformAdminRole
        )
    }

    @Test
    func aConfiguredRoleIsUsedAsGiven() throws {
        #expect(try Self.configuration(platformAdminRole: "trove-platform-admin").platformAdminRole == "trove-platform-admin")
    }

    @Test(arguments: [
        nil, "", " trove-platform-admin", "trove-platform-admin\n", "trove\u{0007}admin",
        String(repeating: "a", count: 256), TestApp.participantRole,
        // Keycloak gives these roles to every account of the realm.
        "offline_access", "uma_authorization", "default-roles-trove-researchers"
    ])
    func aMissingInvalidOrSharedRoleStopsTheStart(role: String?) {
        #expect(throws: ServerError.self) {
            try Self.configuration(platformAdminRole: role).platformAdminRole
        }
    }
}
