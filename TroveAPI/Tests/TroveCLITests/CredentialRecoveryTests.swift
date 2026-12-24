//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import Testing


@testable import TroveCLI


#if os(macOS)
import Security


#endif


private struct DeniedStore: CredentialStore {
    func load(_ key: SessionKey) throws -> StoredSession? {
        throw CLIError.credentialStoreFailed
    }

    func save(_ session: StoredSession, for key: SessionKey) throws {
        Issue.record("Attempted a write after access denial")
    }

    func delete(_ key: SessionKey) throws -> Bool {
        Issue.record("Attempted a deletion after access denial")
        return false
    }
}


#if os(macOS)
extension CredentialKeychainTests {
    @Test(arguments: [true, false])
    func malformedItemIsReplacedByLoginOrRemovedByLogout(install: Bool) async throws {
        let testID = UUID().uuidString
        let fixture = try CredentialTestKeychain()
        defer { fixture.remove() }
        let store = fixture.store
        let key = SessionKey(server: LoginTests.server.appending(path: testID), client: .interactive)
        let http = IdentityHTTPStub([])
        let credentials = SessionCredentials(store: store, http: http)
        var invalid = LoginTests.session(expiresIn: 600)
        invalid.accessToken = " "
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        for bytes in [Data([0xFF]), try encoder.encode(invalid)] {
            let attributes: [String: Any] = [
                kSecUseDataProtectionKeychain as String: false,
                kSecUseKeychain as String: fixture.keychain,
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: store.service,
                kSecAttrAccount as String: key.account,
                kSecValueData as String: bytes
            ]
            let added = SecItemAdd(attributes as CFDictionary, nil)
            try #require(added == errSecSuccess)
            await #expect(throws: CLIError.credentialStoreFailed) { _ = try await credentials.accessToken(for: key) }
            let noRequests = http.requests.isEmpty
            #expect(noRequests)
            if install {
                var replacement = LoginTests.session(expiresIn: 600)
                // The Keychain record encodes timestamps to whole seconds.
                replacement.accessTokenExpiresAt = Date(timeIntervalSince1970: 1_800_000_000)
                replacement.refreshTokenExpiresAt = Date(timeIntervalSince1970: 1_800_001_800)
                let status = try await credentials.install(replacement, for: key)
                #expect(status == .incomplete)
                #expect(try store.load(key) == replacement)
                try store.delete(key)
            } else {
                let result = try await credentials.logout(key)
                let removed = try store.load(key) == nil
                let incomplete = result?.revoked == false
                #expect(removed && incomplete)
            }
        }
        let skippedUntrustedProvider = http.requests.isEmpty
        #expect(skippedUntrustedProvider)
    }
}
#endif


extension LoginTests {
    @Test(arguments: [true, false])
    func malformedSessionRecoveryUsesNoProvider(install: Bool) async throws {
        let key = SessionKey(server: Self.server.appending(path: UUID().uuidString), client: .interactive)
        let store = MemoryCredentialStore(malformedKey: key)
        let http = IdentityHTTPStub([])
        let credentials = SessionCredentials(store: store, http: http)
        let replacement = Self.session(expiresIn: 600)
        await #expect(throws: CLIError.credentialStoreFailed) { _ = try await credentials.accessToken(for: key) }
        if install {
            #expect(try await credentials.install(replacement, for: key) == .incomplete)
        } else {
            #expect(try await credentials.logout(key)?.revoked == false)
        }
        #expect(try store.load(key) == (install ? replacement : nil))
        #expect(http.requests.isEmpty)
    }

    @Test
    func deniedReadPreventsRecovery() async throws {
        let key = SessionKey(server: Self.server, client: .interactive)
        let http = IdentityHTTPStub([])
        let credentials = SessionCredentials(store: DeniedStore(), http: http)
        await #expect(throws: CLIError.credentialStoreFailed) { _ = try await credentials.accessToken(for: key) }
        await #expect(throws: CLIError.credentialStoreFailed) { _ = try await credentials.logout(key) }
        await #expect(throws: CLIError.credentialStoreFailed) { _ = try await credentials.install(Self.session(expiresIn: 600), for: key) }
        #expect(http.requests.isEmpty)
    }

    #if os(macOS)
    @Test(arguments: [errSecAuthFailed, errSecInteractionNotAllowed])
    func keychainAccessErrorsAreStoreFailures(status: OSStatus) {
        let key = SessionKey(server: Self.server, client: .interactive)
        #expect(throws: CLIError.credentialStoreFailed) { try KeychainCredentialStore.decode(nil, status: status, for: key) }
    }
    #endif

    @Test(arguments: [true, false])
    func replacementCanRefreshWhenThePreviousSessionCannotBeRevokedSafely(sharedSession: Bool) async throws {
        let store = MemoryCredentialStore()
        let key = SessionKey(server: Self.server.appending(path: UUID().uuidString), client: .interactive)
        let sid = UUID()
        let priorToken = sharedSession ? IdentityHTTPStub.refreshToken(sessionID: sid, suffix: "old") : "opaque-refresh-token"
        let newToken = IdentityHTTPStub.refreshToken(sessionID: sid, suffix: "new")
        try store.save(Self.session(expiresIn: 0, refresh: priorToken), for: key)
        let http = IdentityHTTPStub([try IdentityHTTPStub.tokens(access: "renewed-access")])
        let credentials = SessionCredentials(store: store, http: http)
        let status = try await credentials.install(Self.session(expiresIn: 0, refresh: newToken), for: key)
        #expect(status == .incomplete)
        #expect(http.requests.isEmpty)
        #expect(try await credentials.accessToken(for: key) == "renewed-access")
        #expect(http.requests.count == 1)
        #expect(http.requests.first?.form["refresh_token"] == newToken)
    }

    @Test
    func failedPriorRevocationKeepsNewLogin() async throws {
        let store = MemoryCredentialStore()
        let key = SessionKey(server: Self.server, client: .interactive)
        let previous = Self.session(expiresIn: 600, refresh: IdentityHTTPStub.refreshToken(sessionID: UUID()))
        let replacement = Self.session(expiresIn: 600, refresh: IdentityHTTPStub.refreshToken(sessionID: UUID()))
        try store.save(previous, for: key)
        let http = IdentityHTTPStub([(503, Data())])
        let status = try await SessionCredentials(store: store, http: http).install(replacement, for: key)
        let installed = try store.load(key) == replacement
        let triedPrevious = http.requests.count == 1 && http.requests.first?.form["token"] == previous.refreshToken
        let summary = SessionSummary.login(replacement, for: key, previousRevocation: status)
        let data = try JSONEncoder().encode(summary)
        let fields = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let reportsIncomplete = fields["previousRevocation"] as? String == "incomplete"
        #expect(reportsIncomplete && installed && triedPrevious)
    }
}
