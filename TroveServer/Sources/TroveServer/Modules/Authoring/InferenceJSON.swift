// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import GroveFHIRContract


enum InferenceJSON {
    /// The accepted member names of a decoded object.
    protocol Fields: Decodable {
        associatedtype CodingKeys
        where CodingKeys: CodingKey, CodingKeys: CaseIterable
    }

    /// Scan for duplicate keys before decoding, then reject names outside the object's wire schema.
    struct Object<Value: Fields>: Decodable {
        let value: Value

        init(from decoder: any Decoder) throws {
            try requireMembers(Value.CodingKeys.self, in: decoder)
            value = try Value(from: decoder)
        }
    }

    private struct Member: CodingKey {
        let stringValue: String
        var intValue: Int? { nil }

        init(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }

    private enum Failure: Error {
        case unexpectedMember
    }

    static func decode<Value: Decodable>(_ type: Value.Type, from bytes: Data) throws -> Value {
        try StrictJSONDocument.validate(bytes, rejectCanonicalAliases: true)
        return try JSONDecoder().decode(type, from: bytes)
    }

    static func requireMembers<Key: CodingKey & CaseIterable>(_ schema: Key.Type, in decoder: any Decoder) throws {
        let allowed = Set(schema.allCases.map { Data($0.stringValue.utf8) })
        let object = try decoder.container(keyedBy: Member.self)
        guard object.allKeys.allSatisfy({ allowed.contains(Data($0.stringValue.utf8)) }) else { throw Failure.unexpectedMember }
    }
}
