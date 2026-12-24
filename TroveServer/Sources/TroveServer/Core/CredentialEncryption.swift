//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Crypto
import Foundation


/// Encrypts credentials with deployment keys. Callers bind their own purpose and version as authenticated data.
struct CredentialEncryption: Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    struct Envelope: Codable, Sendable, Equatable {
        let keyID: String
        let ciphertext: Data
    }

    /// A keyed request proof, never a stored credential or a response field.
    struct RequestTag: Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
        let keyID: String
        let code: Data

        var description: String { "CredentialEncryption.RequestTag(redacted)" }
        var debugDescription: String { description }
        var customMirror: Mirror { Mirror(self, children: EmptyCollection<(label: String?, value: Any)>()) }
    }

    enum Failure: Error {
        case invalidConfiguration
        case unavailable
    }

    let currentKeyID: String
    private let keys: [String: SymmetricKey]

    var description: String { "CredentialEncryption(redacted)" }
    var debugDescription: String { description }
    var customMirror: Mirror { Mirror(self, children: EmptyCollection<(label: String?, value: Any)>()) }

    init(currentKeyID: String, keys: [String: SymmetricKey]) throws {
        guard (1...8).contains(keys.count), keys[currentKeyID] != nil,
              keys.allSatisfy({ !$0.key.isEmpty && $0.key.utf8.count <= 64 && $0.value.bitCount == 256 }) else {
            throw Failure.invalidConfiguration
        }
        self.currentKeyID = currentKeyID
        self.keys = keys
    }

    private static func authenticationKey(_ key: SymmetricKey) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(
            inputKeyMaterial: key,
            info: Data("trove-inference-credential-idempotency-v1".utf8),
            outputByteCount: 32
        )
    }

    private static func requestMessage(credential: Data, binding: Data) throws -> Data {
        guard (1...4096).contains(credential.count), (1...16_384).contains(binding.count) else {
            throw Failure.unavailable
        }
        let bindingLength = UInt32(binding.count).bigEndian
        var message = withUnsafeBytes(of: bindingLength) { Data($0) }
        message.append(binding)
        message.append(credential)
        return message
    }

    func tagRequest(credential: Data, binding: Data) throws -> RequestTag {
        guard let key = keys[currentKeyID] else { throw Failure.invalidConfiguration }
        let message = try Self.requestMessage(credential: credential, binding: binding)
        let code = HMAC<SHA256>.authenticationCode(for: message, using: Self.authenticationKey(key))
        return RequestTag(keyID: currentKeyID, code: Data(code))
    }

    /// Use the key recorded with the original request so deployments can verify a retry after key rotation.
    func matchesRequest(_ tag: RequestTag, credential: Data, binding: Data) throws -> Bool {
        guard let key = keys[tag.keyID], tag.code.count == 32 else { throw Failure.unavailable }
        let message = try Self.requestMessage(credential: credential, binding: binding)
        return HMAC<SHA256>.isValidAuthenticationCode(tag.code, authenticating: message, using: Self.authenticationKey(key))
    }

    func seal(_ bytes: Data, authenticatedData: (String) throws -> Data) throws -> Envelope {
        guard (1...65_536).contains(bytes.count), let key = keys[currentKeyID] else { throw Failure.invalidConfiguration }
        do {
            let box = try AES.GCM.seal(bytes, using: key, authenticating: authenticatedData(currentKeyID))
            guard let ciphertext = box.combined else { throw Failure.unavailable }
            return Envelope(keyID: currentKeyID, ciphertext: ciphertext)
        } catch { throw Failure.unavailable }
    }

    func open(_ envelope: Envelope, authenticatedData: (String) throws -> Data) throws -> Data {
        guard (29...65_564).contains(envelope.ciphertext.count), let key = keys[envelope.keyID] else { throw Failure.unavailable }
        do {
            return try AES.GCM.open(
                AES.GCM.SealedBox(combined: envelope.ciphertext),
                using: key,
                authenticating: authenticatedData(envelope.keyID)
            )
        } catch { throw Failure.unavailable }
    }
}
