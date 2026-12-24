//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation


#if canImport(Security)
import CryptoKit
import Darwin
import Security


#endif

/// Identifies one stored login: the exact API base URL its tokens may be sent to, and the OAuth client.
struct SessionKey: Hashable, Sendable {
    let server: String
    let client: LoginClient

    var account: String {
        "\(client.rawValue) \(server)"
    }

    init(server: URL, client: LoginClient) {
        var value = server.absoluteString
        while value.hasSuffix("/") {
            value.removeLast()
        }
        self.server = value
        self.client = client
    }
}


/// A stored item that was read but cannot be used. Login replaces it and logout removes it.
struct MalformedCredential: Error, Equatable, CustomStringConvertible {
    var description: String { "The stored sign-in is malformed." }
}


enum PlatformCredentialStore {
    /// The macOS Keychain. Other platforms have no store, so only `--token-file` and `--token-stdin` work there.
    static var current: (any CredentialStore)? {
        #if canImport(Security)
        KeychainCredentialStore()
        #else
        nil
        #endif
    }
}


#if canImport(Security)
/// Generic-password items governed by the file-based macOS Keychain and its access controls.
struct KeychainCredentialStore: CredentialStore {
    static let service = "Trove CLI"

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()

    var service: String = Self.service
    #if os(macOS)
    // Tests share an immutable Keychain reference across tasks. Security synchronizes access to the database.
    nonisolated(unsafe) let keychain: SecKeychain?

    init(service: String = Self.service, keychain: SecKeychain? = nil) {
        self.service = service
        self.keychain = keychain
    }
    #endif

    static func decode(_ result: CFTypeRef?, status: OSStatus, for key: SessionKey) throws -> StoredSession? {
        switch status {
        case errSecSuccess:
            guard let data = result as? Data else {
                throw CLIError.credentialStoreFailed
            }
            guard let session = try? Self.decoder.decode(StoredSession.self, from: data), session.isUsableRecord(for: key) else {
                throw MalformedCredential()
            }
            return session
        case errSecItemNotFound:
            return nil
        default:
            throw CLIError.credentialStoreFailed
        }
    }

    func load(_ key: SessionKey) throws -> StoredSession? {
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query(key).merging([
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]) { $1 } as CFDictionary, &result)
        return try Self.decode(result, status: status, for: key)
    }

    func save(_ session: StoredSession, for key: SessionKey) throws {
        guard session.isUsableRecord(for: key), let data = try? Self.encoder.encode(session) else {
            throw CLIError.credentialStoreFailed
        }
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrLabel as String: "Trove CLI sign-in (\(key.client.rawValue))"
        ]
        var status = SecItemUpdate(query(key) as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var item = identity(key).merging(attributes) { $1 }
            #if os(macOS)
            if let keychain {
                item[kSecUseKeychain as String] = keychain
            }
            #endif
            status = SecItemAdd(item as CFDictionary, nil)
        }
        guard status == errSecSuccess else {
            throw CLIError.credentialStoreFailed
        }
    }

    @discardableResult
    func delete(_ key: SessionKey) throws -> Bool {
        switch SecItemDelete(query(key) as CFDictionary) {
        case errSecSuccess: return true
        case errSecItemNotFound: return false
        default: throw CLIError.credentialStoreFailed
        }
    }

    private func query(_ key: SessionKey) -> [String: Any] {
        #if os(macOS)
        var query = identity(key)
        if let keychain {
            query[kSecMatchSearchList as String] = [keychain]
        }
        return query
        #else
        return identity(key)
        #endif
    }

    private func identity(_ key: SessionKey) -> [String: Any] {
        [
            kSecUseDataProtectionKeychain as String: false,
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key.account
        ]
    }
}
#endif


enum PreviousRevocation: String, Encodable {
    case confirmed
    case incomplete
}


/// Resolves the bearer token of a stored login, refreshing it shortly before expiry.
///
/// Refresh, login and logout of one sign-in hold `CredentialAccountLock`, so concurrent CLI processes
/// never send the same refresh token twice and each sees the tokens the previous one stored.
struct SessionCredentials: Sendable {
    /// Refresh this long before the access token expires, so a request does not start with a token about to lapse.
    static let refreshMargin: TimeInterval = 60

    let store: any CredentialStore
    let http: any IdentityHTTP

    func accessToken(for key: SessionKey, now: Date? = nil) async throws -> String {
        if let session = try load(key), session.accessTokenExpiresAt.timeIntervalSince(now ?? Date()) > Self.refreshMargin {
            return session.accessToken
        }
        return try await CredentialAccountLock.withLock(for: key) {
            // Another process may have refreshed, replaced or removed the sign-in while this one waited.
            guard let session = try load(key) else {
                throw CLIError.loginRequired
            }
            let instant = now ?? Date()
            if session.accessTokenExpiresAt.timeIntervalSince(instant) > Self.refreshMargin {
                return session.accessToken
            }
            guard let refreshed = try await TokenEndpoint.refresh(session, http: http, now: instant) else {
                // The identity provider ended this session; keep no unusable credential.
                try store.delete(key)
                throw CLIError.loginRequired
            }
            try store.save(refreshed, for: key)
            return refreshed.accessToken
        }
    }

    /// Stores a new login and revokes the previous credential when it belongs to a different session.
    @discardableResult
    func install(_ session: StoredSession, for key: SessionKey) async throws -> PreviousRevocation? {
        try await CredentialAccountLock.withLock(for: key) {
            let previous: StoredSession?
            do {
                previous = try store.load(key)
            } catch is MalformedCredential {
                // An unreadable item names no identity provider that could be trusted with a revocation.
                try store.save(session, for: key)
                return .incomplete
            }
            try store.save(session, for: key)
            guard let previous else {
                return nil
            }
            // Keycloak revokes the client session. Both credentials can belong to the same browser sign-in.
            guard let oldSessionID = previous.refreshSessionID, let newSessionID = session.refreshSessionID,
                  oldSessionID != newSessionID else {
                return .incomplete
            }
            do {
                try await TokenEndpoint.revoke(previous, http: http)
                return .confirmed
            } catch {
                return .incomplete
            }
        }
    }

    /// Removes the current sign-in, then revokes its refresh token. Returns nil when none is stored.
    func logout(_ key: SessionKey) async throws -> (session: StoredSession?, revoked: Bool)? {
        try await CredentialAccountLock.withLock(for: key) {
            let current: StoredSession?
            do {
                current = try store.load(key)
            } catch is MalformedCredential {
                try store.delete(key)
                return (nil, false)
            }
            guard let current else {
                return nil
            }
            try store.delete(key)
            do {
                try await TokenEndpoint.revoke(current, http: http)
                return (current, true)
            } catch {
                return (current, false)
            }
        }
    }

    /// A malformed item is reported as a store failure; it never reaches an identity provider.
    private func load(_ key: SessionKey) throws -> StoredSession? {
        do {
            return try store.load(key)
        } catch is MalformedCredential {
            throw CLIError.credentialStoreFailed
        }
    }
}


/// Secure storage for login sessions. Sessions are never written to files. Callers that change a
/// sign-in hold `CredentialAccountLock` for its key.
protocol CredentialStore: Sendable {
    /// Throws `MalformedCredential` for an item that exists but cannot be used.
    func load(_ key: SessionKey) throws -> StoredSession?
    func save(_ session: StoredSession, for key: SessionKey) throws
    @discardableResult
    func delete(_ key: SessionKey) throws -> Bool
}
