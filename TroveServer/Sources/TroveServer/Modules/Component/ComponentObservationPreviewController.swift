//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import GroveQuestionnaireFHIR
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
        let projected: [QuestionnaireObservationPreview]
        do {
            projected = try QuestionnaireObservationPreview.project(questionnaire: definition, responseItems: responseItems)
        } catch let ObservationExtractionError.componentIncomplete(measurement, missing) {
            throw previewRefusal("Panel '\(measurement)' needs an answer for component '\(missing)'.")
        } catch is QuestionnaireObservationPreview.LayoutError {
            throw previewRefusal("The extraction preview does not support repeated groups or answers nested under a question.")
        } catch is ObservationExtractionError {
            throw previewRefusal("Check the extraction roles, measurement codes, units and answers.")
        }
        return projected.map(Components.Schemas.QuestionnaireObservationPreviewReading.init)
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


extension Components.Schemas.QuestionnaireObservationPreviewReading {
    fileprivate init(_ measurement: QuestionnaireObservationPreview) {
        self.init(code: .init(measurement.code))
        category = measurement.categories.isEmpty ? nil : measurement.categories.map(Components.Schemas.QuestionnaireObservationPreviewConcept.init)
        switch measurement.value {
        case .quantity(let quantity):
            valueQuantity = .init(quantity)
        case .boolean(let value):
            valueBoolean = value
        case .codeableConcept(let concept):
            valueCodeableConcept = .init(concept)
        case nil:
            component = measurement.components.map { .init(code: .init($0.code), valueQuantity: .init($0.value)) }
        }
    }
}


extension Components.Schemas.QuestionnaireObservationPreviewConcept {
    fileprivate init(_ concept: QuestionnaireObservationPreview.Concept) {
        self.init(coding: concept.coding.map {
            .init(system: $0.system, version: $0.version, code: $0.code, display: $0.display)
        }, text: concept.text)
    }
}


extension Components.Schemas.QuestionnaireScenarioQuantity {
    fileprivate init(_ quantity: QuestionnaireObservationPreview.Quantity) {
        self.init(
            value: Double(quantity.value.description),
            comparator: quantity.comparator.flatMap { ComparatorPayload(rawValue: $0.rawValue) },
            unit: quantity.unit,
            system: quantity.system,
            code: quantity.code
        )
    }
}
