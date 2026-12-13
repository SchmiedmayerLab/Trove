//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

#if os(macOS)
import Foundation
import Security
import Testing


@testable import TroveCLI


/// A private file-based Keychain for synthetic credentials, independent of the login Keychain.
struct CredentialTestKeychain {
    let keychain: SecKeychain
    private let directory: URL
    var path: String { Self.path(in: directory) }
    var store: KeychainCredentialStore { KeychainCredentialStore(keychain: keychain) }

    init() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "trove-keychain-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        do {
            var reference: SecKeychain?
            let password = Array(UUID().uuidString.utf8)
            let status = password.withUnsafeBytes {
                SecKeychainCreate(Self.path(in: directory), UInt32($0.count), $0.baseAddress, false, nil, &reference)
            }
            try #require(status == errSecSuccess, "Could not create the credential test Keychain")
            keychain = try #require(reference)
        } catch {
            try FileManager.default.removeItem(at: directory)
            throw error
        }
        self.directory = directory
    }

    static func reopen(_ path: String) throws -> KeychainCredentialStore {
        var reference: SecKeychain?
        let status = SecKeychainOpen(path, &reference)
        try #require(status == errSecSuccess, "Could not reopen the credential test Keychain")
        let keychain: SecKeychain = try #require(reference)
        return KeychainCredentialStore(keychain: keychain)
    }

    private static func path(in directory: URL) -> String {
        directory.appending(path: "credentials.keychain").path
    }

    func remove() {
        let status = SecKeychainDelete(keychain)
        #expect(status == errSecSuccess, "Could not delete the credential test Keychain")
        #expect(throws: Never.self) { try FileManager.default.removeItem(at: directory) }
    }
}


struct CredentialKeychainTests {}
#endif
