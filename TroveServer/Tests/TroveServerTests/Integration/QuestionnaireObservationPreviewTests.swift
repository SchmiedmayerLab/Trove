//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Fluent
import Foundation
import Testing
import TroveAPIServer
@testable import TroveServer
import VaporTesting


struct QuestionnaireObservationPreviewTests {
    private typealias PreviewInput = Components.Schemas.QuestionnaireObservationPreviewInput
    private typealias Item = Components.Schemas.QuestionnaireScenarioItem

    private static func answer(_ linkID: String, _ value: Double, unit: String) -> Item {
        .init(linkId: linkID, answer: [.init(valueQuantity: .init(value: value, unit: unit, system: "http://unitsofmeasure.org", code: unit))])
    }

    private static func preview(
        _ items: [Item], path: String, revision: UUID, token: String?, on app: Application
    ) async throws -> TestingHTTPResponse {
        try await app.sendRequest(.POST, path, beforeRequest: { request in
            request.bearerAuth(token)
            request.headers.replaceOrAdd(name: "If-Match", value: "\"\(revision.uuidString)\"")
            try request.encodeJSONBody(PreviewInput(item: items))
        })
    }

    private static func verifyMeasurements(_ report: Components.Schemas.QuestionnaireObservationPreviewReport) throws {
        #expect(report.guideRevision == FHIRValidationClient.contractRevision)
        #expect(report.sha256 == "96859bdae2a98e6254db0c6b1728a22840c0c3ad253bfee61b16e7654f527db2")
        #expect(report.observations.map { $0.code.coding?.first?.code } == ["29463-7", "85354-9"])
        let bodyWeight = try #require(report.observations.first)
        #expect(bodyWeight.valueQuantity?.value == 72.5)
        #expect(bodyWeight.valueQuantity?.code == "kg")
        let panel = try #require(report.observations.last?.component)
        #expect(panel.map { $0.code.coding?.first?.code } == ["8480-6", "8462-4"])
        #expect(panel.map { $0.valueQuantity.value } == [118, 76])
        #expect(panel.allSatisfy { $0.valueQuantity.system == "http://unitsofmeasure.org" && $0.valueQuantity.code == "mm[Hg]" })
        #expect(report.observations.allSatisfy { $0.category?.first?.coding?.first?.code == "vital-signs" })
    }

    private static func addingCalculatedWeight(to bytes: Data) throws -> String {
        var resource = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        var items = try #require(resource["item"] as? [[String: Any]])
        let weight = try #require(items.firstIndex { $0["linkId"] as? String == "question-1" })
        var extensions = try #require(items[weight]["extension"] as? [[String: Any]])
        extensions.append([
            "url": "http://hl7.org/fhir/uv/sdc/StructureDefinition/sdc-questionnaire-calculatedExpression",
            "valueExpression": ["language": "text/fhirpath", "expression": "100"]
        ])
        items[weight]["extension"] = extensions
        resource["item"] = items
        return String(decoding: try JSONSerialization.data(withJSONObject: resource), as: UTF8.self)
    }

    private static func verifyUnsupportedExpression(
        using bytes: Data, answers: [Item], study: Study, token: String?, on app: Application
    ) async throws {
        let calculatedWeight = try addingCalculatedWeight(to: bytes)
        let evaluation = try QuestionnaireScenarios.evaluate(
            Data(calculatedWeight.utf8), scenarios: [.init(name: "Preview", item: answers)]
        )
        #expect(evaluation.results.first?.complete == true)
        #expect(!evaluation.graph.complete)
        let component = Component(
            studyId: try study.requireId(),
            data: .questionnaire(.init(questionnaire: calculatedWeight)),
            name: "Calculated Home Vitals"
        )
        try await component.create(on: app.db)
        let path = try "\(apiBasePath)/studies/\(study.requireId())/components/\(component.requireId())/observation-preview"
        let unsupported = try await preview(answers, path: path, revision: study.draftRevision, token: token, on: app)
        #expect(unsupported.status == .unprocessableEntity)
    }

    private static func verifyNoSideEffects(study: Study, on app: Application) async throws {
        let unchanged = try #require(try await Study.find(study.requireId(), on: app.db))
        #expect(unchanged.draftRevision == study.draftRevision)
        #expect(try await StudyPublicationCandidate.query(on: app.db).count() == 0)
        #expect(try await PublishedStudy.query(on: app.db).count() == 0)
        #expect(try await TaskCompletionFixture.count("task_completions", on: app) == 0)
        #expect(try await TaskCompletionFixture.count("clinical_events", on: app) == 0)
        #expect(try await TaskCompletionFixture.count("study_data_grants", on: app) == 0)
    }

    @Test
    func previewsTheExactHomeVitalsDraftWithoutWritingResults() async throws {
        try await TestApp.withApp { app, token in
            let group = try await GroupFixtures.createGroup(on: app.db)
            let study = try await StudyFixtures.createStudy(on: app.db, groupId: group.requireId())
            let fixture = try #require(Bundle.module.url(forResource: "unit12-conformance-draft", withExtension: "json", subdirectory: "HomeVitals"))
            let bytes = try Data(contentsOf: fixture)
            let component = Component(
                studyId: try study.requireId(),
                data: .questionnaire(.init(questionnaire: String(decoding: bytes, as: UTF8.self))),
                name: "Home Vitals"
            )
            try await component.create(on: app.db)
            let path = try "\(apiBasePath)/studies/\(study.requireId())/components/\(component.requireId())/observation-preview"
            let weight = Self.answer("question-1", 72.5, unit: "kg")
            let systolic = Self.answer("question-2", 118, unit: "mm[Hg]")
            let diastolic = Self.answer("question-3", 76, unit: "mm[Hg]")
            let answers = [weight, Item(linkId: "group-1", item: [systolic, diastolic])]
            let response = try await Self.preview(answers, path: path, revision: study.draftRevision, token: token, on: app)
            try #require(response.status == .ok)
            let report = try response.content.decode(Components.Schemas.QuestionnaireObservationPreviewReport.self)
            #expect(report.componentId == (try component.requireId()).uuidString)
            #expect(report.draftRevision == study.draftRevision.uuidString)
            try Self.verifyMeasurements(report)

            let incomplete = [weight, Item(linkId: "group-1", item: [systolic])]
            let refused = try await Self.preview(incomplete, path: path, revision: study.draftRevision, token: token, on: app)
            #expect(refused.status == .unprocessableEntity)
            let unitWithoutValue = Item(linkId: "question-1", answer: [
                .init(valueQuantity: .init(unit: "kg", system: "http://unitsofmeasure.org", code: "kg"))
            ])
            let unitOnly = [unitWithoutValue, Item(linkId: "group-1", item: [systolic, diastolic])]
            #expect(try await Self.preview(unitOnly, path: path, revision: study.draftRevision, token: token, on: app).status == .unprocessableEntity)

            try await Self.verifyUnsupportedExpression(using: bytes, answers: answers, study: study, token: token, on: app)
            #expect(try await Self.preview(answers, path: path, revision: UUID(), token: token, on: app).status == .preconditionFailed)
            #expect(try await Self.preview(answers, path: path, revision: study.draftRevision, token: nil, on: app).status == .unauthorized)
            try await Self.verifyNoSideEffects(study: study, on: app)
        }
    }
}
