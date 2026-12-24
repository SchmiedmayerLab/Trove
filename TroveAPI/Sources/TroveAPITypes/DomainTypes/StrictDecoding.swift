//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//


private struct MemberKey: CodingKey {
    let stringValue: String
    var intValue: Int? { nil }

    init(stringValue: String) {
        self.stringValue = stringValue
    }

    init?(intValue: Int) {
        nil
    }
}


extension CodingUserInfoKey {
    /// Set to `true` when decoding a request body a caller sends, so members its schema does not declare are rejected.
    ///
    /// Stored rows and responses decode without it and keep tolerating members a later or earlier schema adds.
    public static let rejectsUnknownMembers =
        CodingUserInfoKey(rawValue: "org.trove.rejectsUnknownMembers")! // swiftlint:disable:this force_unwrapping
}


extension Decoder {
    /// Rejects an object member outside `knownKeys` when ``CodingUserInfoKey/rejectsUnknownMembers`` is set.
    public func rejectUnknownMembers(_ knownKeys: Set<String>) throws {
        guard userInfo[.rejectsUnknownMembers] as? Bool == true else {
            return
        }
        let container = try container(keyedBy: MemberKey.self)
        if let unknown = container.allKeys.first(where: { !knownKeys.contains($0.stringValue) }) {
            throw DecodingError.dataCorruptedError(forKey: unknown, in: container, debugDescription: "Unknown member")
        }
    }
}
