//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//


/// Note: This type is mapped from Components.Schemas.StudyDetailContent via typeOverrides in the OpenAPI generator config files.
public struct StudyDetailContent: Codable, Sendable, Hashable {
    /// The members its schema declares; a request body with any other member is rejected.
    public static let members: Set<String> = ["title", "shortTitle", "explanationText", "shortExplanationText"]

    public var title: String
    public var shortTitle: String?
    public var explanationText: String?
    public var shortExplanationText: String?

    public init(title: String, shortTitle: String? = nil, explanationText: String? = nil, shortExplanationText: String? = nil) {
        self.title = title
        self.shortTitle = shortTitle
        self.explanationText = explanationText
        self.shortExplanationText = shortExplanationText
    }

    /// Rejects unknown members only in request bodies, which set `CodingUserInfoKey.rejectsUnknownMembers`.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        title = try container.decode(String.self, forKey: .title)
        shortTitle = try container.decodeIfPresent(String.self, forKey: .shortTitle)
        explanationText = try container.decodeIfPresent(String.self, forKey: .explanationText)
        shortExplanationText = try container.decodeIfPresent(String.self, forKey: .shortExplanationText)
        try decoder.rejectUnknownMembers(Self.members)
    }
}
