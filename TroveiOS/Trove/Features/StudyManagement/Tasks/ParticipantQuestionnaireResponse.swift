//
// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import GroveFHIRContract
import GroveQuestionnaire
import GroveQuestionnaireFHIR
import ModelsR4
import TroveAPITypes


enum ParticipantQuestionnaireResponse {
    static func build(
        from answers: QuestionnaireResponses,
        publishedQuestionnaire: Data,
        subject: Reference,
        renderedIn locale: Locale,
        authored: (date: Date, timeZone: TimeZone),
        writerContext: () throws -> QuestionnaireWriterContext = { try currentWriterContext() }
    ) throws -> ModelsR4.QuestionnaireResponse {
        let instrument = try JSONDecoder().decode(ModelsR4.Questionnaire.self, from: publishedQuestionnaire)
        let extracts = TaskQuestionnaireExtraction.isSupported(instrument)
        return try ResourceBuilder().response(
            from: answers,
            subject: subject,
            author: extracts ? subject : nil,
            writerContext: extracts ? try writerContext() : nil,
            renderedIn: locale,
            authored: authored.date,
            authoredTimeZone: authored.timeZone
        )
    }

    static func currentWriterContext(bundle: Foundation.Bundle = .main) throws -> QuestionnaireWriterContext {
        let info = bundle.infoDictionary ?? [:]
        guard let system = info["TroveQuestionnaireWriterIdentifierSystem"] as? String, !system.isEmpty else {
            throw ExchangeIdentityError.missingIdentifierSystem
        }
        guard let identifier = bundle.bundleIdentifier, !identifier.isEmpty else {
            throw QuestionnaireWriterContextError.missingApplicationIdentifier
        }
        guard let name = (info["CFBundleDisplayName"] ?? info["CFBundleName"]) as? String, !name.isEmpty else {
            throw QuestionnaireWriterContextError.missingApplicationName
        }
        guard let version = info["CFBundleShortVersionString"] as? String, !version.isEmpty else {
            throw QuestionnaireWriterContextError.missingApplicationVersion
        }
        return try QuestionnaireWriterContext(
            applicationIdentifier: BusinessIdentifier(system: IdentifierSystem(system), value: identifier),
            applicationName: name,
            applicationVersion: version
        )
    }
}
