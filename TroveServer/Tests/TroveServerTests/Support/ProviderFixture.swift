//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Crypto
import Fluent
import Foundation
import SQLKit
import Testing
@testable import TroveServer
import Vapor


enum ProviderFixture {
    actor Authorization: ProviderAuthorizationClient {
        var exchanges = 0
        var refreshes = 0
        var failExchange = false
        var refreshFailure: (any Error)?
        /// Accounts whose refresh token is refused while others are refreshed.
        var refusedAccounts: Set<String> = []
        /// Runs while a refresh waits for its answer.
        var duringRefresh: (@Sendable () async throws -> Void)?
        var accountID = "123"
        var credentialLifetime: TimeInterval = 600
        /// Gives each account its own access token, so that a transport can tell the accounts apart.
        private var hasAccountTokens = false

        func setAccount(_ id: String) { accountID = id }
        func useAccountTokens() { hasAccountTokens = true }
        func setCredentialLifetime(_ seconds: TimeInterval) { credentialLifetime = seconds }
        func setExchangeFailure() { failExchange = true }
        func setRefreshFailure(_ failure: (any Error)?) { refreshFailure = failure }
        func setRefusedAccounts(_ ids: Set<String>) { refusedAccounts = ids }
        func setDuringRefresh(_ action: @escaping @Sendable () async throws -> Void) { duringRefresh = action }

        func exchange(registration: ProviderRegistration, code: String, redirect: URL, verifier: String?) async throws -> ProviderCredentials {
            exchanges += 1
            if failExchange { throw ProviderFailure.unavailable }
            return credentials(registration: registration, accountID: accountID)
        }

        func refresh(registration: ProviderRegistration, credentials: ProviderCredentials) async throws -> ProviderCredentials {
            refreshes += 1
            try await duringRefresh?()
            if let refreshFailure { throw refreshFailure }
            if refusedAccounts.contains(credentials.accountID) { throw ProviderFailure.reauthorizationRequired }
            return self.credentials(registration: registration, accountID: credentials.accountID)
        }

        private func credentials(registration: ProviderRegistration, accountID: String) -> ProviderCredentials {
            .init(
                accessToken: hasAccountTokens ? accountID : "synthetic-access",
                refreshToken: "synthetic-refresh",
                expiresAt: Date().addingTimeInterval(credentialLifetime),
                scopes: registration.scopes,
                accountID: accountID
            )
        }
    }

    /// Stands for another link of the same registration that is refreshed at this moment.
    static func refreshAnotherLink(on database: any Database) async throws {
        try await ProviderSQL.sql(database).raw("UPDATE provider_registrations SET last_refresh = \(bind: Date())").run()
    }

    static func registration(
        id: UUID = UUID(), sourceTokens: Set<String> = ["getmeas:1", "getmeas:9+10", "getmeas:11"]
    ) throws -> ProviderRegistration {
        .init(
            id: id,
            provider: .withings,
            displayName: "Synthetic Withings",
            controller: "test-controller",
            region: "test-region",
            clientID: "synthetic-client",
            redirects: [.init(id: "native", uri: try #require(URL(string: "https://example.test/oauth/callback")))],
            scopes: ["user.metrics"],
            sourceTokens: sourceTokens,
            supportsPKCE: false
        )
    }

    static func service(on app: Application, authorization: Authorization) throws -> ProviderConnectionService {
        try .init(
            database: app.db,
            vault: .init(currentKeyID: "synthetic", keys: ["synthetic": SymmetricKey(data: Data(repeating: 0x35, count: 32))]),
            sourceKeyring: TestApp.sourceKeyring(),
            authorization: authorization
        )
    }

    static func state(_ intent: ProviderConnectionService.LinkIntent) throws -> String {
        try #require(URLComponents(url: intent.authorizationURL, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "state" }?.value)
    }
}
