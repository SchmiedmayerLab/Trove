//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation


#if canImport(Darwin)
import CryptoKit
import Darwin


#else
import Crypto
import Glibc


#endif


/// Serializes operations that can rotate or revoke a credential, including their network requests.
enum CredentialAccountLock {
    static func withLock<Result: Sendable>(
        for key: SessionKey, operation: @Sendable () async throws -> Result
    ) async throws -> Result {
        let support = try FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
        )
        let directory = support.appendingPathComponent("Trove", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let digest = SHA256.hash(data: Data(key.account.utf8)).map { String(format: "%02x", $0) }.joined()
        let path = directory.appendingPathComponent("session-" + digest + ".lock").path
        // Keep the empty file across runs so every opener locks the same inode.
        let descriptor = open(path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else {
            throw CLIError.credentialStoreFailed
        }
        defer { close(descriptor) }
        while flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK || errno == EINTR else {
                throw CLIError.credentialStoreFailed
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        try Task.checkCancellation()
        return try await operation()
    }
}
