//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Testing
@testable import TroveServer


struct TeamInvitationSettingsTests {
    @Test
    func theSettingsChooseTheIdentityKindAndTheDomains() throws {
        let local = try TeamInvitationSettings.configured(environment: [:])
        #expect(local.kind == .email && local.allowedDomains.isEmpty && local.identityClaim == nil)
        let provider = try TeamInvitationSettings.configured(environment: [
            "KEYCLOAK_IDENTITY_CLAIM": "trove_identity", "TEAM_INVITATION_DOMAINS": "stanford.edu, med.stanford.edu"
        ])
        #expect(provider.kind == .account && provider.identityClaim == "trove_identity")
        #expect(provider.allowedDomains == ["stanford.edu", "med.stanford.edu"])
        #expect(try TeamInvitationSettings.configured(environment: ["KEYCLOAK_IDENTITY_CLAIM": ""]).kind == .email)
        // The researcher realm takes the username from the identity provider, such as a Stanford SUNet ID.
        #expect(try TeamInvitationSettings.configured(environment: ["KEYCLOAK_IDENTITY_CLAIM": "preferred_username"]).kind == .account)
        #expect(try TeamInvitationSettings.configured(environment: ["KEYCLOAK_IDENTITY_CLAIM": "upn"]).kind == .account)
    }

    @Test(arguments: [
        ["KEYCLOAK_IDENTITY_CLAIM": "trove identity"], ["KEYCLOAK_IDENTITY_CLAIM": "claim\u{00E9}"],
        ["TEAM_INVITATION_DOMAINS": "Stanford.edu"], ["TEAM_INVITATION_DOMAINS": "stanford"], ["TEAM_INVITATION_DOMAINS": "a.edu,,b.edu"],
        ["TEAM_INVITATION_DOMAINS": "-a.edu"], ["TEAM_INVITATION_DOMAINS": "*.stanford.edu"],
        ["KEYCLOAK_IDENTITY_CLAIM": "email"], ["KEYCLOAK_IDENTITY_CLAIM": "name"], ["KEYCLOAK_IDENTITY_CLAIM": "sub"],
        ["KEYCLOAK_IDENTITY_CLAIM": "locale"], ["KEYCLOAK_IDENTITY_CLAIM": "phone_number"],
        ["KEYCLOAK_IDENTITY_CLAIM": "trove.identity"]
    ])
    func invalidSettingsStopTheStart(environment: [String: String]) {
        #expect(throws: ServerError.self) { try TeamInvitationSettings.configured(environment: environment) }
    }

    @Test
    func valuesAreASCIILowercaseWithoutSurroundingWhiteSpace() {
        #expect(TeamInvitationSettings.normalized(" JDoe\t", kind: .account) == "jdoe")
        #expect(TeamInvitationSettings.normalized("Jane.Doe@Example.COM", kind: .email) == "jane.doe@example.com")
        #expect(TeamInvitationSettings.normalized("j\u{00F6}rg", kind: .account) == nil)
        #expect(TeamInvitationSettings.normalized("j doe", kind: .account) == nil)
        #expect(TeamInvitationSettings.normalized(String(repeating: "a", count: 256), kind: .account) == nil)
        #expect(TeamInvitationSettings.normalized("jdoe", kind: .email) == nil)
        #expect(TeamInvitationSettings.normalized("jdoe@", kind: .email) == nil)
        #expect(TeamInvitationSettings.domain(of: "jdoe@stanford.edu") == "stanford.edu")
        #expect(TeamInvitationSettings.domain(of: "jdoe") == nil)
    }
}
