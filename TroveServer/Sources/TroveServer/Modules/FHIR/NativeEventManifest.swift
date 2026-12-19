// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import GroveFHIRContract


/// Returned by the synthetic inspector. The current Grove evaluator supplies no complete, qualified witness.
struct NativeEventWitness: Sendable {
    let manifest: NativeEventManifest
    let validatorIdentity: String
    let inputSHA256: String
    let complete: Bool
    let admissionQualified: Bool
    let outcome: ProfileValidationResult.Outcome
}

/// Test-only qualification evidence. The approved identity is supplied independently of the original manifest bytes.
struct NativeEventManifest: Codable, Equatable, Sendable {
    let purpose: FHIRValidationClient.Purpose
    let contractRevision: String
    let referenceValidatorIdentity: String
    let buildSHA256: String
    let guideSHA256: String
    let terminologySHA256: String
    let scopeSHA256: String

    static func verified(_ bytes: Data, approvedIdentity: String) -> Self? {
        guard approvedIdentity == "sha256:" + FHIRValidationClient.digest(bytes),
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
