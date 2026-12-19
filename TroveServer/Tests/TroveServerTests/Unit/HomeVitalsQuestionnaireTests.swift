//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import GroveQuestionnaire
import GroveQuestionnaireFHIR
import ModelsR4
import Testing
@testable import TroveServer


struct HomeVitalsQuestionnaireTests {
    private static let instant = Date(timeIntervalSince1970: 1_790_035_200)
    private static let fixtureDigest = "c95dc676e65544958338ecad42517dd4b1000072d058913a91c3f9d15d5c7175"

    private static func fixture() throws -> Data {
        let url = try #require(Bundle.module.url(forResource: "questionnaire", withExtension: "json", subdirectory: "HomeVitals"))
        return try Data(contentsOf: url)
    }

    private static func expectRejected(_ questionnaire: [String: Any], rule: String, path: String) async throws {
        let service = QuestionnaireValidationService(validator: QuestionnaireWorkerReply.validator())
        let bytes = try JSONSerialization.data(withJSONObject: questionnaire)
        let result = try await service.validate(bytes: bytes, evaluationInstant: instant)
        #expect(result.status == .invalid)
        #expect(result.evidence == nil)
        #expect(result.diagnostics.contains { $0.rule == rule && $0.path == path }, "\(result.diagnostics)")
    }

    @Test
    func admitsTheExactGuideFixtureThroughTroveAndGrove() async throws {
        let bytes = try Self.fixture()
        #expect(FHIRValidationClient.digest(bytes) == Self.fixtureDigest)
        let validator = FHIRValidationClient(expectedIdentity: QuestionnaireWorkerReply.identity, sendForPurpose: { purpose, submitted in
            #expect(purpose == .questionnaire)
            #expect(submitted == bytes)
            return (200, try QuestionnaireWorkerReply.body(for: submitted))
        })
        let result = try await QuestionnaireValidationService(validator: validator).validate(bytes: bytes, evaluationInstant: Self.instant)
        #expect(result.status == .valid, "\(result.diagnostics)")
        let evidence = try #require(result.evidence)
        #expect(evidence.sha256 == Self.fixtureDigest)
        #expect(evidence.language == "en-US")

        let fhir = try JSONDecoder().decode(ModelsR4.Questionnaire.self, from: bytes)
        let questionnaire = try GroveQuestionnaire.Questionnaire(fhir, clock: .fixed(at: Self.instant, in: .gmt))
        let weight = try #require(questionnaire.sections.flatMap(\.tasks).first { $0.id == "body-weight" })
        #expect(weight.observationExtraction?.marking == .extracts(true))
        let panel = try #require(questionnaire.sections.first { $0.id == "blood-pressure" })
        #expect(panel.observationExtraction?.marking == .extracts(true))
        #expect(weight.observationExtraction?.categories.flatMap(\.codes).map(\.code) == ["vital-signs"])
        #expect(panel.observationExtraction?.categories.flatMap(\.codes).map(\.code) == ["vital-signs"])
        #expect(panel.tasks.map(\.observationExtraction?.marking) == [.relation("component"), .relation("component")])
        for (task, unitCode) in [(weight, "kg")] + panel.tasks.map({ ($0, "mm[Hg]") }) {
            guard case .numeric(let config) = task.kind.variant else {
                Issue.record("Expected a numeric task for \(task.id)")
                continue
            }
            #expect(config.unitCode == unitCode)
            #expect(config.unitSystem?.absoluteString == "http://unitsofmeasure.org")
        }
    }

    @Test
    func admitsTheFixedUnitOnADecimalItem() async throws {
        let bytes = Data("""
            {"resourceType":"Questionnaire","id":"fixed-unit","title":"Fixed unit","status":"active","language":"en-US","item":[{
                "linkId":"weight","text":"Weight","type":"decimal","extension":[{
                    "url":"http://hl7.org/fhir/StructureDefinition/questionnaire-unit",
                    "valueCoding":{"system":"http://unitsofmeasure.org","code":"kg"}
                }]
            }]}
            """.utf8)
        let service = QuestionnaireValidationService(validator: QuestionnaireWorkerReply.validator())
        let result = try await service.validate(bytes: bytes, evaluationInstant: Self.instant)
        #expect(result.status == .valid, "\(result.diagnostics)")
        #expect(result.evidence != nil)
    }

    @Test(arguments: [TroveServer.ValidationStatus.invalid, .unavailable])
    func localAdmissionStillRequiresOfficialValidation(status: TroveServer.ValidationStatus) async throws {
        let finding = QuestionnaireWorkerReply.finding("official-control")
        let validator = QuestionnaireWorkerReply.validator(status: status, diagnostics: status == .invalid ? [finding] : [])
        let result = try await QuestionnaireValidationService(validator: validator)
            .validate(bytes: Self.fixture(), evaluationInstant: Self.instant)
        #expect(result.status == status)
        #expect(result.evidence == nil)
        if status == .invalid {
            #expect(result.diagnostics.contains(finding))
        }
    }

    @Test(arguments: [
        ("item", "extension", "https://example.org/unsupported", "item-extension", "Questionnaire.item[0].extension[0]"),
        ("item", "extension", "http://hl7.org/fhir/StructureDefinition/questionnaire-unitOption-extra", "item-extension", "Questionnaire.item[0].extension[0]"),
        ("item", "modifierExtension", "http://hl7.org/fhir/StructureDefinition/questionnaire-unitOption", "modifier-extension", "Questionnaire.item[0].modifierExtension"),
        ("answerOption", "extension", "http://hl7.org/fhir/StructureDefinition/questionnaire-unitOption", "extension-location", "Questionnaire.item[0].answerOption[0].extension"),
        ("root", "extension", "http://hl7.org/fhir/uv/sdc/StructureDefinition/sdc-questionnaire-observationExtract", "resource-extension", "Questionnaire.extension[0]")
    ])
    func rejectsUnsupportedURLsAndLocations(location: String, member: String, url: String, rule: String, path: String) async throws {
        let declaration = ["url": url, "valueBoolean": true] as [String: Any]
        var item: [String: Any] = ["linkId": "weight", "text": "Weight", "type": "quantity"]
        var questionnaire: [String: Any] = ["resourceType": "Questionnaire", "status": "active", "language": "en-US"]
        switch location {
        case "item": item[member] = [declaration]
        case "answerOption": item[location] = [["valueString": "Option", member: [declaration]]]
        default: questionnaire[member] = [declaration]
        }
        questionnaire["item"] = [item]
        try await Self.expectRejected(questionnaire, rule: rule, path: path)
    }

    @Test
    func rejectsNestedExtensionsInAnAdmittedUnit() async throws {
        var questionnaire = try #require(try JSONSerialization.jsonObject(with: Self.fixture()) as? [String: Any])
        var items = try #require(questionnaire["item"] as? [[String: Any]])
        var extensions = try #require(items[0]["extension"] as? [[String: Any]])
        var coding = try #require(extensions[2]["valueCoding"] as? [String: Any])
        coding["extension"] = [["url": "https://example.org/nested", "valueBoolean": true]]
        extensions[2]["valueCoding"] = coding
        items[0]["extension"] = extensions
        questionnaire["item"] = items
        try await Self.expectRejected(
            questionnaire, rule: "extension-location", path: "Questionnaire.item[0].extension[2].valueCoding.extension"
        )
    }
}
