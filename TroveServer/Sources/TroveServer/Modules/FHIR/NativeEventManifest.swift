// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import GroveFHIRContract


/// Exact per-record evidence from the selected native evaluator.
struct NativeEventWitness: Sendable {
    let manifest: NativeEventManifest
    let validatorIdentity: String
    let inputSHA256: String
    let complete: Bool
    let admissionQualified: Bool
    let outcome: ProfileValidationResult.Outcome
}

/// Qualification evidence. Its approved identity is supplied independently of the original manifest bytes.
struct NativeEventManifest: Codable, Equatable, Sendable {
    private enum CodingKeys: String, CodingKey, CaseIterable {
        case purpose, contractRevision, referenceValidatorIdentity
        case buildSHA256, guideSHA256, terminologySHA256, scopeSHA256
    }

    static let maximumBytes = 4 * 1024

    // The current linked Grove package exposes neither a qualified complete graph scope nor its
    // independent build/guide/terminology/scope identities. A reviewed qualified Grove pin must
    // supply this value from its actual linked evaluator, independently of operator configuration.
    static let linkedIdentity: Self? = nil

    let purpose: FHIRValidationClient.Purpose
    let contractRevision: String
    let referenceValidatorIdentity: String
    let buildSHA256: String
    let guideSHA256: String
    let terminologySHA256: String
    let scopeSHA256: String

    static func verified(_ bytes: Data, approvedIdentity: String) -> Self? {
        guard !bytes.isEmpty, bytes.count <= maximumBytes,
              approvedIdentity == "sha256:" + FHIRValidationClient.digest(bytes),
              (try? StrictJSONDocument.validate(bytes, rejectCanonicalAliases: true)) != nil,
              let object = (try? JSONSerialization.jsonObject(with: bytes)) as? [String: Any],
              Set(object.keys) == Set(CodingKeys.allCases.map(\.rawValue)),
              let manifest = try? JSONDecoder().decode(Self.self, from: bytes),
              manifest.purpose == .event, manifest.contractRevision == FHIRValidationClient.contractRevision,
              manifest.referenceValidatorIdentity != approvedIdentity,
              manifest.referenceValidatorIdentity.hasPrefix("sha256:") else {
            return nil
        }
        let hashes = [
            String(manifest.referenceValidatorIdentity.dropFirst(7)), manifest.buildSHA256,
            manifest.guideSHA256, manifest.terminologySHA256, manifest.scopeSHA256
        ]
        guard hashes.allSatisfy({ digest in
            digest.utf8.count == 64 && digest.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
        }) else { return nil }
        return manifest
    }
}
