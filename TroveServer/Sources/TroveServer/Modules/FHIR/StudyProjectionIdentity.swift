// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Crypto
import Foundation


/// Addresses local to one frozen capture and one custody event. The independently generated seed stays in the private capture.
struct StudyProjectionIdentity: Sendable {
    private let captureSeed: UUID
    private let event: UUID

    init(captureSeed: UUID, event: UUID) {
        self.captureSeed = captureSeed
        self.event = event
    }

    static func projected(_ identity: Self?, name: String) -> UUID {
        identity?.derive(name) ?? UUID()
    }

    static func entryURL(identity: Self?, originalAddress: String) -> String {
        "urn:uuid:" + projected(identity, name: "entry/" + originalAddress).uuidString.lowercased()
    }

    func derive(_ name: String) -> UUID {
        let input = "trove-study-projection-v1/\(event.uuidString.lowercased())/\(name)"
        let key = SymmetricKey(data: Data(captureSeed.uuidString.lowercased().utf8))
        var bytes = Array(HMAC<SHA256>.authenticationCode(for: Data(input.utf8), using: key).prefix(16))
        // UUIDv8 permits an application-defined digest while preserving the standard UUID variant.
        bytes[6] = (bytes[6] & 0x0f) | 0x80
        bytes[8] = (bytes[8] & 0x3f) | 0x80
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }
}
