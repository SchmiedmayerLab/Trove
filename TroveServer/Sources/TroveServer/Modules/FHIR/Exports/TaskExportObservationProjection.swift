// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import GroveFHIRContract
import TroveAPITypes


enum TaskExportObservationProjection {
    /// Recheck the exact retained pair before using the shared Grove extraction path.
    static func projectRetained(
        _ pair: (questionnaire: Data, response: Data),
        digests: (questionnaire: String, response: String),
        language: LanguageTag,
        receiptID: UUID,
        context: QuestionnaireObservationProjection.Context
    ) async throws -> (record: ExchangeRecord, bundle: ExchangeGraph) {
        let validation = QuestionnaireResponseValidationService.validateRetainedCompletion(
            questionnaire: pair.questionnaire, response: pair.response, language: language
        )
        guard validation.status == .valid, validation.questionnaireSHA256 == digests.questionnaire,
              validation.responseSHA256 == digests.response else { throw FHIRValidationClient.invalid }

        let subject = context.subject.identifier
        try TaskResponseAttribution.check(pair.response, requiresAuthor: true, subject: (subject.system.rawValue, subject.value))
        return try await QuestionnaireObservationProjection.project(
            questionnaire: pair.questionnaire, response: pair.response, acceptedReceiptID: receiptID, context: context
        )
    }
}
