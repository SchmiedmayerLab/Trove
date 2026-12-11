//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//


extension Decoder {
    /// Rejects an object member outside `knownKeys`, as the generated schemas with `additionalProperties: false` do.
    func rejectUnknownMembers(_ knownKeys: Set<String>) throws {
        let container = try container(keyedBy: MemberKey.self)
        if let unknown = container.allKeys.first(where: { !knownKeys.contains($0.stringValue) }) {
            throw DecodingError.dataCorruptedError(forKey: unknown, in: container, debugDescription: "Unknown member")
        }
    }
}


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
