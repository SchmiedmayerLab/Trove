//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import Synchronization
import Testing


@testable import TroveCLI


/// One consumer per signal. Sending before the waiter starts leaves a buffered notification.
private struct Signal: Sendable {
    private let signal = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))

    func send() {
        signal.continuation.yield(())
        signal.continuation.finish()
    }

    func wait() async throws {
        var iterator = signal.stream.makeAsyncIterator()
        guard await iterator.next() != nil else { throw CancellationError() }
    }
}


/// Signals after the waiter has captured its login, before it acquires the account lock.
struct ObservedStore: CredentialStore {
    let base: any CredentialStore
    let observed: @Sendable () throws -> Void

    func load(_ key: SessionKey) throws -> StoredSession? {
        let session = try base.load(key)
        try observed()
        return session
    }

    func save(_ session: StoredSession, for key: SessionKey) throws {
        try base.save(session, for: key)
    }

    @discardableResult
    func delete(_ key: SessionKey) throws -> Bool {
        try base.delete(key)
    }
}


final class MemoryCredentialStore: CredentialStore, @unchecked Sendable {
    private let sessions: Mutex<[SessionKey: Result<StoredSession, MalformedCredential>]>

    init(malformedKey: SessionKey? = nil) {
        sessions = Mutex(malformedKey.map { [$0: .failure(MalformedCredential())] } ?? [:])
    }

    func load(_ key: SessionKey) throws -> StoredSession? {
        try sessions.withLock { try $0[key]?.get() }
    }

    func save(_ session: StoredSession, for key: SessionKey) throws {
        sessions.withLock { $0[key] = .success(session) }
    }

    @discardableResult
    func delete(_ key: SessionKey) throws -> Bool {
        sessions.withLock { $0.removeValue(forKey: key) != nil }
    }
}


extension LoginTests {
    private func uniqueKey() -> SessionKey {
        SessionKey(server: Self.server.appendingPathComponent(UUID().uuidString), client: .interactive)
    }

    @Test(.timeLimit(.minutes(2)))
    func concurrentRefreshPostsOnce() async throws {
        try await checkSingleRefresh(writer: MemoryCredentialStore(), reopened: nil)
    }

    fileprivate func checkSingleRefresh(writer: any CredentialStore, reopened: (any CredentialStore)?) async throws {
        let reader = reopened ?? writer
        let key = uniqueKey()
        let entered = Signal()
        let observed = Signal()
        let release = Signal()
        let original = Self.session(expiresIn: 0)
        try writer.save(original, for: key)
        defer { _ = try? writer.delete(key) }
        let winner = UUID().uuidString
        let firstHTTP = IdentityHTTPStub([try IdentityHTTPStub.tokens(access: winner)]) {
            entered.send()
            try await release.wait()
        }
        let duplicate = IdentityHTTPStub([try IdentityHTTPStub.json(["error": "invalid_grant"], status: 400)])
        async let first = SessionCredentials(store: writer, http: firstHTTP).accessToken(for: key)
        try await entered.wait()
        let waiting = SessionCredentials(store: ObservedStore(base: reader, observed: observed.send), http: duplicate)
        async let second = waiting.accessToken(for: key)
        try await observed.wait()
        release.send()
        let values = try await (first, second)
        let persisted = try reader.load(key)
        let usedWinner = values.0 == winner && values.1 == winner && persisted?.accessToken == winner
        #expect(usedWinner && persisted?.refreshToken == original.refreshToken)
        let postedOnce = firstHTTP.requests.count == 1 && duplicate.requests.isEmpty
        #expect(postedOnce)
    }

    @Test(.timeLimit(.minutes(2)))
    func anotherAccountRefreshesWhileFirstIsWaiting() async throws {
        let store = MemoryCredentialStore()
        let firstKey = uniqueKey()
        let secondKey = uniqueKey()
        try store.save(Self.session(expiresIn: 0), for: firstKey)
        try store.save(Self.session(expiresIn: 0), for: secondKey)
        let entered = Signal()
        let release = Signal()
        let slow = IdentityHTTPStub([try IdentityHTTPStub.tokens()]) {
            entered.send()
            try await release.wait()
        }
        async let first = SessionCredentials(store: store, http: slow).accessToken(for: firstKey)
        try await entered.wait()
        let other = IdentityHTTPStub([try IdentityHTTPStub.tokens()])
        _ = try await SessionCredentials(store: store, http: other).accessToken(for: secondKey)
        release.send()
        _ = try await first
        let refreshedBoth = slow.requests.count == 1 && other.requests.count == 1
        #expect(refreshedBoth)
    }

    @Test(.timeLimit(.minutes(2)), arguments: [true, false])
    func queuedCommandUsesTheSignInStoredBeforeIt(logout: Bool) async throws {
        let store = MemoryCredentialStore()
        let key = uniqueKey()
        try store.save(Self.session(expiresIn: 0), for: key)
        let observed = Signal()
        let locked = Signal()
        let replacement: StoredSession = {
            var session = Self.session(expiresIn: 600, refresh: UUID().uuidString)
            session.accessToken = "replacement-access"
            return session
        }()
        let http = IdentityHTTPStub(logout ? [(200, Data())] : [])
        let waiting = SessionCredentials(store: ObservedStore(base: store, observed: observed.send), http: http)
        async let install: Void = CredentialAccountLock.withLock(for: key) {
            locked.send()
            if !logout {
                try await observed.wait()
            }
            try store.save(replacement, for: key)
        }
        try await locked.wait()
        if logout {
            let result = try await waiting.logout(key)
            #expect(result?.session == replacement && result?.revoked == true)
            #expect(http.requests.first?.form["token"] == replacement.refreshToken)
            #expect(try store.load(key) == nil)
        } else {
            // The expired sign-in it first read was replaced; it uses the replacement without a refresh.
            #expect(try await waiting.accessToken(for: key) == "replacement-access")
            #expect(http.requests.isEmpty)
        }
        try await install
    }

    @Test(.timeLimit(.minutes(2)), arguments: [true, false])
    func logoutAndReplacementRevokeRotatedCredential(logout: Bool) async throws {
        let store = MemoryCredentialStore()
        let key = uniqueKey()
        try store.save(Self.session(expiresIn: 0), for: key)
        let entered = Signal()
        let release = Signal()
        let started = Signal()
        let rotated = IdentityHTTPStub.refreshToken(sessionID: UUID())
        let first = IdentityHTTPStub([try IdentityHTTPStub.tokens(refresh: rotated)]) {
            entered.send()
            try await release.wait()
        }
        async let refresh = SessionCredentials(store: store, http: first).accessToken(for: key)
        try await entered.wait()
        let revoke = IdentityHTTPStub([(200, Data())])
        let next = Self.session(expiresIn: 600, refresh: IdentityHTTPStub.refreshToken(sessionID: UUID()))
        let credentials = SessionCredentials(store: store, http: revoke)
        async let mutation: Void = {
            if logout {
                // Logout reads only under the account lock, so it signals before queueing for it.
                started.send()
                let result = try await credentials.logout(key)
                let revoked = result?.revoked == true
                #expect(revoked)
            } else {
                started.send()
                try await credentials.install(next, for: key)
            }
        }()
        try await started.wait()
        release.send()
        _ = try await (refresh, mutation)
        let revokedRotation = revoke.requests.count == 1 && revoke.requests.first?.form["token"] == rotated
        let expectedState = try store.load(key) == (logout ? nil : next)
        #expect(revokedRotation && expectedState)
    }

    @Test
    func refreshPreservesAnUnrotatedRefreshTokenAndItsExpiry() async throws {
        let store = MemoryCredentialStore()
        let key = uniqueKey()
        let original = Self.session(expiresIn: 0)
        try store.save(original, for: key)
        let reply = try IdentityHTTPStub.json(["token_type": "Bearer", "access_token": UUID().uuidString, "expires_in": 300])
        _ = try await SessionCredentials(store: store, http: IdentityHTTPStub([reply])).accessToken(for: key)
        let saved = try store.load(key)
        let preserved = saved?.refreshToken == original.refreshToken && saved?.refreshTokenExpiresAt == original.refreshTokenExpiresAt
        #expect(preserved)
    }

    @Test(arguments: [400, 401])
    func otherOAuthErrorsRetainSession(status: Int) async throws {
        let store = MemoryCredentialStore()
        let key = uniqueKey()
        let original = Self.session(expiresIn: 0)
        try store.save(original, for: key)
        for body in [Data(), try IdentityHTTPStub.json(["error": "invalid_client"]).1] {
            let credentials = SessionCredentials(store: store, http: IdentityHTTPStub([(status, body)]))
            await #expect(throws: CLIError.identityProviderFailed) { _ = try await credentials.accessToken(for: key) }
            let preserved = try store.load(key) == original
            #expect(preserved)
        }
    }
}

#if os(macOS)
extension CredentialKeychainTests {
    @Test(.timeLimit(.minutes(2)))
    func concurrentRefreshAcrossReopenedKeychain() async throws {
        let fixture = try CredentialTestKeychain()
        defer { fixture.remove() }
        let reopened = try CredentialTestKeychain.reopen(fixture.path)
        try await LoginTests().checkSingleRefresh(writer: fixture.store, reopened: reopened)
    }
}
#endif
