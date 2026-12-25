//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import ModelsR4
import TroveAPIServer


extension Controller {
    private static func measurementPreview(
        _ bytes: Data, scenario: Components.Schemas.QuestionnaireScenario
    ) throws -> [Components.Schemas.QuestionnaireObservationPreviewReading] {
        let evaluation = try evaluate(bytes, scenarios: [scenario])
        guard evaluation.graph.complete else {
            throw previewRefusal("Resolve the questionnaire's unsupported expressions or conditions before extracting measurements.")
        }
        guard let answers = evaluation.results.first, answers.complete else {
            throw previewRefusal("Resolve the invalid or unevaluated preview answers before extracting measurements.")
        }
        let decoder = JSONDecoder()
        guard let definition = try? decoder.decode(ModelsR4.Questionnaire.self, from: bytes),
              let responseItems = try? decoder.decode([QuestionnaireResponseItem].self, from: JSONEncoder().encode(answers.response)) else {
            throw previewRefusal("The draft or preview answers cannot be read as FHIR R4.")
        }
        return try ObservationPreviewProjection.readings(questionnaire: definition, responseItems: responseItems)
    }

    private static func previewRefusal(_ detail: String) -> ServerError {
        ServerError(status: .unprocessableContent, title: "Questionnaire Observation Preview", detail: detail)
    }

    func previewQuestionnaireObservations(
        _ input: Operations.PreviewQuestionnaireObservations.Input
    ) async throws -> Operations.PreviewQuestionnaireObservations.Output {
        let studyID = try input.path.studyId.requireId()
        let componentID = try input.path.componentId.requireId()
        let expectedRevision = try DraftRevision.parse(ifMatch: input.headers.ifMatch)
        guard case .json(let body) = input.body else {
            throw ServerError.jsonBodyRequired
        }
        let scenario = Components.Schemas.QuestionnaireScenario(name: "Preview", item: body.item)
        try Components.Schemas.QuestionnaireScenarioInput(scenarios: [scenario]).validateBounds()
        let (revision, component) = try await studyService.readQuestionnaire(
            studyID: studyID,
            componentID: componentID,
            operation: .inspect,
            purpose: "observation previews",
            stage: .execution,
            expectedRevision: expectedRevision
        )
        let bytes = Data(component.questionnaire.utf8)
        let outcome = Result { try Self.measurementPreview(bytes, scenario: scenario) }
        try await studyService.readDraft(id: studyID, operation: .inspect, disclosingRevision: revision) { study, _ in
            try study.requireDraftRevision(revision)
        }
        return .ok(.init(body: .json(.init(
            componentId: componentID.uuidString,
            draftRevision: revision.uuidString,
            sha256: FHIRValidationClient.digest(bytes),
            guideRevision: FHIRValidationClient.contractRevision,
            observations: try outcome.get()
        ))))
    }
}
