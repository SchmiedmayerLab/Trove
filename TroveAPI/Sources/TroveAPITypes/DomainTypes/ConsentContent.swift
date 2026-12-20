//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//


/// Note: This type is mapped from Components.Schemas.StudyConsent via typeOverrides in the OpenAPI generator config files.
public struct ConsentContent: Codable, Sendable, Hashable {
    /// The members its schema declares; a request body with any other member is rejected.
    public static let members: Set<String> = ["title", "content"]

    public var title: String
    public var content: String

    public init(title: String = "", content: String = "") {
        self.title = title
        self.content = content
    }

    /// Rejects unknown members only in request bodies, which set `CodingUserInfoKey.rejectsUnknownMembers`.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        title = try container.decode(String.self, forKey: .title)
        content = try container.decode(String.self, forKey: .content)
        try decoder.rejectUnknownMembers(Self.members)
    }
}
