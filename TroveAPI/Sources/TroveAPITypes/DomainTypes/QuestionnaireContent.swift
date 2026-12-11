//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//


/// One FHIR Questionnaire holding its base language and every translation, as exact JSON text.
///
/// Note: This type is mapped from Components.Schemas.QuestionnaireContent via typeOverrides in the OpenAPI generator config files.
public struct QuestionnaireContent: Hashable, Codable, Sendable {
    /// The members its schema declares; a request body with any other member is rejected.
    public static let members: Set<String> = ["questionnaire"]

    /// FHIR Questionnaire JSON; `Questionnaire.language` names the base language.
    public let questionnaire: String

    public init(questionnaire: String) {
        self.questionnaire = questionnaire
    }

    /// Rejects members other than `questionnaire` only in request bodies, which set `CodingUserInfoKey.rejectsUnknownMembers`.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        questionnaire = try container.decode(String.self, forKey: .questionnaire)
        try decoder.rejectUnknownMembers(Self.members)
    }
}
