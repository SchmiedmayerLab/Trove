// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import SwiftASN1
@_spi(FixedExpiryValidationTime) import X509


/// The existing Secrets Manager string format. Keep both PEM values in memory together.
struct PublishedCertificate: Codable, Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    enum CodingKeys: String, CodingKey {
        case chain = "tls.crt"
        case key = "tls.key"
    }

    struct Validity: Sendable {
        let start: Date
        let end: Date

        var isCurrent: Bool {
            let now = Date()
            return start <= now && now < end
        }

        func advances(_ previous: Self) -> Bool {
            start > previous.start && end > previous.end
        }
    }

    let chain: String
    let key: String

    var description: String { "<TLS identity>" }
    var debugDescription: String { description }

    static func decode(_ value: String) throws -> Self {
        // Two PEM strings and their two field names contain no embedded quotes. JSONDecoder alone
        // silently accepts duplicate fields and would choose one of two conflicting identities.
        guard value.utf8.count(where: { $0 == 34 }) == 8,
              let pair = try? JSONDecoder().decode(Self.self, from: Data(value.utf8)) else {
            throw CertificatePublisher.Failure.invalidIdentity
        }
        return pair
    }

    private static func documents(_ text: String) throws -> [PEMDocument] {
        guard text.utf8.count <= 65_536 else { throw CertificatePublisher.Failure.invalidIdentity }
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n").trimmingCharacters(in: .newlines)
        let documents = try PEMDocument.parseMultiple(pemString: normalized)
        // The parser skips surrounding text. Reject it, extra keys and mixed PEM payloads.
        guard !documents.isEmpty, documents.map(\.pemString).joined(separator: "\n") == normalized else {
            throw CertificatePublisher.Failure.invalidIdentity
        }
        return documents
    }

    func encoded() throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let bytes = try encoder.encode(self)
        guard bytes.count <= 65_536 else { throw CertificatePublisher.Failure.invalidIdentity }
        return String(decoding: bytes, as: UTF8.self)
    }

    func validate(hostname: String, roots: CertificateStore) async throws -> Validity {
        let validity = try await validate(hostname: hostname, roots: roots, at: Date())
        guard validity.isCurrent else { throw CertificatePublisher.Failure.invalidIdentity }
        return validity
    }

    /// Only used for an exact, independently recorded AWSPREVIOUS serving pair, at the successor's AWS creation time.
    func validatePredecessor(hostname: String, roots: CertificateStore, successorCreated: Date) async throws -> Validity {
        guard successorCreated <= Date() else { throw CertificatePublisher.Failure.invalidIdentity }
        return try await validate(hostname: hostname, roots: roots, at: successorCreated)
    }

    private func validate(hostname: String, roots: CertificateStore, at instant: Date) async throws -> Validity {
        do {
            let certificates = try Self.documents(chain).map { try Certificate(pemDocument: $0) }
            let keys = try Self.documents(key)
            guard let leaf = certificates.first, keys.count == 1, let document = keys.first,
                  try Certificate.PrivateKey(pemDocument: document).publicKey == leaf.publicKey,
                  try leaf.extensions.basicConstraints == .notCertificateAuthority,
                  try leaf.extensions.keyUsage?.digitalSignature == true,
                  try leaf.extensions.extendedKeyUsage?.contains(.serverAuth) == true,
                  try leaf.extensions.subjectAlternativeNames == SubjectAlternativeNames([.dnsName(hostname)]) else {
                throw CertificatePublisher.Failure.invalidIdentity
            }
            var verifier = Verifier(rootCertificates: roots) {
                RFC5280Policy(fixedExpiryValidationTime: instant)
                ServerIdentityPolicy(serverHostname: hostname, serverIP: nil)
            }
            let result = await verifier.validate(leaf: leaf, intermediates: CertificateStore(certificates.dropFirst()))
            guard case let .validCertificate(path) = result, path.dropLast().elementsEqual(certificates),
                  leaf.notValidBefore <= instant, instant < leaf.notValidAfter else {
                throw CertificatePublisher.Failure.invalidIdentity
            }
            for issuer in path.dropFirst() {
                guard try issuer.extensions.keyUsage?.keyCertSign != false,
                      try issuer.extensions.extendedKeyUsage?.contains(.serverAuth) != false else {
                    throw CertificatePublisher.Failure.invalidIdentity
                }
            }
            return Validity(start: leaf.notValidBefore, end: leaf.notValidAfter)
        } catch {
            throw CertificatePublisher.Failure.invalidIdentity
        }
    }
}
