//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import Testing
@testable import TroveServer


struct PlatformAdministrationAuthorizationTests {
    private static let role = "platform-inf\u{00e9}rence"
    private static let equivalentRole = "platform-infe\u{0301}rence"
    private static let issuer = "https://identity.example/realms/caf\u{00e9}"
    private static let subject = "op\u{00e9}rator"

    private static let unexpectedLookup = GrantorAuthorityProvider { _ in
        Issue.record("The gate should reject this request before contacting the identity provider")
        throw ServerError.forbidden
    }

    private static func token(
        roles: [String] = [role],
        access: KeycloakClientPolicy.Access = .interactive,
        delegationID: UUID? = nil,
        expiry: Date? = .distantFuture,
        realm: KeycloakRealm = .researcher
    ) -> AuthContext {
        .init(
            issuer: issuer,
            subject: subject,
            email: "",
            roles: roles,
            realm: realm,
            participantRole: "participant",
            executingClientID: "trove-cli",
            clientAccess: access,
            delegationID: delegationID,
            tokenExpiresAt: expiry
        )
    }

    private static func identity(
        issuer: String = issuer,
        subject: String = subject,
        enabled: Bool = true,
        roles: [String] = [role]
    ) -> GrantorAuthority {
        .init(issuer: issuer, subject: subject, enabled: enabled, roles: roles)
    }

    @Test
    func platformRoleAloneReturnsOriginalAuditContext() async throws {
        let context = Self.token()
        let service = AuthorizationService(
            grantorAuthority: Self.unexpectedLookup,
            platformAuthority: .init { actor in
                #expect(actor == context.auditContext.actor)
                return Self.identity()
            }
        )
        let audit = try await AuthContext.$current.withValue(context) {
            try await service.authorizePlatformAdministration(role: Self.role)
        }
        #expect(audit.actor == context.auditContext.actor)
        #expect(audit.correlationID == context.auditContext.correlationID)
        #expect(audit.executingClientID == context.auditContext.executingClientID)
        #expect(audit.delegationID == nil)
    }

    @Test
    func missingTokenRequiresAuthentication() async {
        let service = AuthorizationService(platformAuthority: Self.unexpectedLookup)
        await #expect {
            try await AuthContext.$current.withValue(nil) {
                try await service.authorizePlatformAdministration(role: Self.role)
            }
        } throws: { ($0 as? ServerError)?.status == .unauthorized }
    }

    @Test(arguments: [nil as String?, ""])
    func missingOrEmptyConfiguredRoleDenies(role: String?) async {
        let service = AuthorizationService(platformAuthority: Self.unexpectedLookup)
        await #expect {
            try await AuthContext.$current.withValue(Self.token(roles: [Self.role, ""])) {
                try await service.authorizePlatformAdministration(role: role)
            }
        } throws: { ($0 as? ServerError)?.status == .forbidden }
    }

    @Test(arguments: [
        token(roles: [equivalentRole]),
        token(roles: ["researcher"]),
        token(access: .delegatedDraft, delegationID: UUID()),
        token(access: .delegatedDraft),
        token(delegationID: UUID()),
        token(expiry: nil),
        token(expiry: .distantPast),
        // Only accounts of the researcher realm administer the platform.
        token(realm: .participant)
    ])
    private func ineligibleTokenDeniesBeforeLookup(_ context: AuthContext) async {
        let service = AuthorizationService(platformAuthority: Self.unexpectedLookup)
        await #expect {
            try await AuthContext.$current.withValue(context) {
                try await service.authorizePlatformAdministration(role: Self.role)
            }
        } throws: { ($0 as? ServerError)?.status == .forbidden }
    }

    @Test(arguments: [
        identity(enabled: false),
        identity(roles: []),
        identity(roles: [equivalentRole]),
        identity(issuer: "https://identity.example/realms/cafe\u{0301}"),
        identity(subject: "ope\u{0301}rator")
    ])
    private func liveIdentityMustMatchExactly(_ identity: GrantorAuthority) async {
        let service = AuthorizationService(platformAuthority: .init { _ in identity })
        await #expect {
            try await AuthContext.$current.withValue(Self.token()) {
                try await service.authorizePlatformAdministration(role: Self.role)
            }
        } throws: { ($0 as? ServerError)?.status == .forbidden }
    }

    @Test
    func unavailableIdentityProviderFailsClosed() async {
        let service = AuthorizationService(grantorAuthority: Self.unexpectedLookup)
        await #expect {
            try await AuthContext.$current.withValue(Self.token()) {
                try await service.authorizePlatformAdministration(role: Self.role)
            }
        } throws: { ($0 as? ServerError)?.status == .serviceUnavailable }
    }

    @Test
    func tokenThatExpiresDuringLookupDenies() async {
        await confirmation { lookedUp in
            let context = Self.token(expiry: Date().addingTimeInterval(1))
            let service = AuthorizationService(platformAuthority: .init { _ in
                lookedUp()
                try await Task.sleep(for: .seconds(1))
                return Self.identity()
            })
            await #expect {
                try await AuthContext.$current.withValue(context) {
                    try await service.authorizePlatformAdministration(role: Self.role)
                }
            } throws: { ($0 as? ServerError)?.status == .forbidden }
        }
    }
}
