//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//


/// Note: This type is mapped from Components.Schemas.InformationalContent via typeOverrides in the OpenAPI generator config files.
public struct InformationalContent: Hashable, Codable, Sendable {
    /// The members its schema declares; a request body with any other member is rejected.
    public static let members: Set<String> = ["title", "lede", "content"]

    public let title: String
    public let lede: String?
    public let content: String

    public init(title: String, content: String, lede: String? = nil) {
        self.title = title
        self.lede = lede
        self.content = content
    }

    /// Rejects unknown members only in request bodies, which set `CodingUserInfoKey.rejectsUnknownMembers`.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        title = try container.decode(String.self, forKey: .title)
        lede = try container.decodeIfPresent(String.self, forKey: .lede)
        content = try container.decode(String.self, forKey: .content)
        try decoder.rejectUnknownMembers(Self.members)
    }
}
