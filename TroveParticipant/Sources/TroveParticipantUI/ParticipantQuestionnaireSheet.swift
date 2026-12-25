// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import GroveQuestionnaire
import GroveQuestionnaireUI
import SwiftUI


/// Presents the prepared Grove questionnaire in the language pinned to the task session.
public struct ParticipantQuestionnaireSheet: View {
    private let questionnaire: Questionnaire
    private let language: String
    private let onResult: @MainActor (QuestionnaireResponses?) async throws -> Void

    public var body: some View {
        QuestionnaireSheet(questionnaire) { result in
            switch result {
            case .completed(let answers):
                try await onResult(answers)
            case .cancelled:
                try await onResult(nil)
            }
        }
            .environment(\.locale, Locale(identifier: language))
            .environment(\.layoutDirection, Locale.Language(identifier: language).characterDirection == .rightToLeft
                ? .rightToLeft : .leftToRight)
    }

    /// Passes the answers on completion and nil on dismissal without submission.
    public init(
        _ questionnaire: Questionnaire,
        language: String,
        onResult: @escaping @MainActor (QuestionnaireResponses?) async throws -> Void
    ) {
        self.questionnaire = questionnaire
        self.language = language
        self.onResult = onResult
    }
}
