// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation


/// The operator provides the original manifest bytes and an independently approved SHA-256 identity.
/// Read once at service configuration; a missing or incompatible value leaves official admission active.
struct NativeEventQualificationInput: Sendable {
    let bytes: Data
    let approvedIdentity: String

    init?(base64: String?, approvedIdentity: String?) {
        guard let base64, base64.utf8.count <= ((NativeEventManifest.maximumBytes + 2) / 3) * 4,
              let bytes = Data(base64Encoded: base64), !bytes.isEmpty, bytes.count <= NativeEventManifest.maximumBytes,
              let approvedIdentity else {
            return nil
        }
        self.bytes = bytes
        self.approvedIdentity = approvedIdentity
    }

    func verified(
        linked: NativeEventManifest?, admissionQualified: Bool, referenceIdentity: String?
    ) -> NativeEventManifest? {
        guard admissionQualified, let linked, linked.referenceValidatorIdentity == referenceIdentity,
              let manifest = NativeEventManifest.verified(bytes, approvedIdentity: approvedIdentity),
              manifest == linked else {
            return nil
        }
        return manifest
    }
}
