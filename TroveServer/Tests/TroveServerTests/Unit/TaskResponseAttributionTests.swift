// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import GroveFHIRContract
import GroveQuestionnaireFHIR
import ModelsR4
import Testing
import TroveAPITypes
@testable import TroveServer


@Suite
struct TaskResponseAttributionTests {
    private static let subject = (
        system: "urn:trove:study:00000000-0000-0000-0000-000000000001:participants",
        value: "00000000-0000-0000-0000-000000000002"
    )
    private static let observationExtractURL = "http://hl7.org/fhir/uv/sdc/StructureDefinition/sdc-questionnaire-observationExtract"
    private static let writerURL = QuestionnaireWriterContext.canonicalURL.value?.url.absoluteString

    static func guideWriterContext() throws -> [String: Any] {
        let response = try object(fixture("questionnaire-response"))
        let extensions = try #require(response["extension"] as? [[String: Any]])
        return try #require(extensions.first { $0["url"] as? String == writerURL })
    }

    private static func fixture(_ name: String) throws -> Data {
        let url = try #require(Foundation.Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "HomeVitals"))
        return try Data(contentsOf: url)
    }

    private static func object(_ bytes: Data) throws -> [String: Any] {
        try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
    }

    private static func response(_ change: (inout [String: Any]) throws -> Void = { _ in }) throws -> Data {
        var response = try object(fixture("questionnaire-response"))
        let patient: [String: Any] = ["type": "Patient", "identifier": ["system": subject.system, "value": subject.value]]
        response["subject"] = patient
        response["author"] = patient
        response["source"] = patient
        try change(&response)
        return try JSONSerialization.data(withJSONObject: response, options: [.sortedKeys])
    }

    private static func check(_ response: Data, questionnaire: Data? = nil) throws {
        let instrument = try questionnaire ?? fixture("questionnaire")
        try TaskResponseAttribution.check(response, requiresAuthor: TaskQuestionnaireExtraction.isSupported(instrument), subject: subject)
    }

    @Test
    func acceptsGuideContextAndBoundActorsWithIdenticalRetryBytes() throws {
        let response = try Self.response()
        let retried = response
        try Self.check(response)
        try Self.check(retried)
        try Self.check(Self.response { $0.removeValue(forKey: "source") })
        #expect(retried == response)
    }

    @Test(arguments: ["author", "source"])
    func refusesActorsFromAnotherStudyOrPresentedAsLiteralReferences(actor: String) throws {
        for reference in [
            ["type": "Patient", "identifier": ["system": "urn:other-study", "value": Self.subject.value]],
            ["reference": "Patient/GroveQuestionnairePatientExample"]
        ] {
            let response = try Self.response { $0[actor] = reference }
            #expect(throws: ServerError.self) { try Self.check(response) }
            #expect(throws: ServerError.self) {
                try TaskResponseAttribution.check(response, requiresAuthor: false, subject: Self.subject)
            }
        }
    }

    @Test
    func requiresExplicitAuthorForExtractionOnly() throws {
        let noAuthor = try Self.response { $0.removeValue(forKey: "author") }
        #expect(throws: ServerError.self) { try Self.check(noAuthor) }
        // A marker explicitly set to false does not make an ordinary instrument an extraction instrument.
        let ordinary = Data(#"""
        {
          "resourceType": "Questionnaire",
          "status": "active",
          "item": [{
            "linkId": "weight",
            "type": "quantity",
            "extension": [{"url": "\#(Self.observationExtractURL)", "valueBoolean": false}]
          }]
        }
        """#.utf8)
        let noActors = try Self.response {
            $0.removeValue(forKey: "author")
            $0.removeValue(forKey: "source")
            let extensions = try #require($0["extension"] as? [[String: Any]])
            $0["extension"] = extensions.filter { $0["url"] as? String != Self.writerURL }
        }
        try Self.check(noActors, questionnaire: ordinary)
        try Self.check(noAuthor, questionnaire: ordinary)
    }

    @Test(arguments: [false, true])
    func acceptsAnAuthorlessResponseForUnsupportedExtraction(providerOnly: Bool) throws {
        let code = providerOnly ? "73708-0" : "29463-7"
        let marker = providerOnly ? #""valueBoolean": true"# : #""valueCode": "derived""#
        let questionnaire = Data("""
        {
          "resourceType": "Questionnaire",
          "status": "active",
          "item": [{
            "linkId": "weight",
            "type": "quantity",
            "code": [{"system": "http://loinc.org", "code": "\(code)"}],
            "extension": [{"url": "\(Self.observationExtractURL)", \(marker)}]
          }]
        }
        """.utf8)
        let noAuthor = try Self.response { $0.removeValue(forKey: "author") }
        #expect(!TaskQuestionnaireExtraction.isSupported(questionnaire))
        try Self.check(noAuthor, questionnaire: questionnaire)
    }

    @Test
    func refusesDuplicateIncompleteOrNonFactWriterContext() throws {
        let writer = try Self.guideWriterContext()
        let children = try #require(writer["extension"] as? [[String: Any]])
        let applicationName = try #require(children.first { $0["url"] as? String == "applicationName" })
        let duplicate = try Self.response { $0["extension"] = [writer, writer] }
        #expect(throws: ServerError.self) { try Self.check(duplicate) }

        let childVariants: [[[String: Any]]] = [
            children.filter { $0["url"] as? String != "applicationVersion" },
            children + [applicationName],
            children.filter { $0["url"] as? String != "applicationIdentifier" }
                + [["url": "applicationIdentifier", "valueIdentifier": ["system": "relative/path", "value": "app"]]],
            children + [["url": "performer", "valueReference": ["reference": "Patient/another"]]],
            children + [["url": "hostModel", "extension": [["url": "unexpected", "valueString": "nested"]]]]
        ]
        for parts in childVariants {
            var invalidWriter = writer
            invalidWriter["extension"] = parts
            let response = try Self.response { $0["extension"] = [invalidWriter] }
            #expect(throws: ServerError.self) { try Self.check(response) }
        }
    }

    @Test
    func acceptsEveryFactGroveWritesAboutTheAppAndItsHost() throws {
        let context = try QuestionnaireWriterContext(
            applicationIdentifier: BusinessIdentifier(system: "https://example.org/fhir/NamingSystem/application", value: "org.example.app"),
            applicationName: "Synthetic App",
            applicationVersion: "1.2.3",
            applicationBuild: "45",
            hostModel: "iPhone18,1",
            hostOperatingSystemName: "iOS",
            hostOperatingSystemVersion: "27.2.0",
            hostOperatingSystemBuild: "24C100"
        )
        var written = try JSONDecoder().decode(ModelsR4.QuestionnaireResponse.self, from: Self.fixture("questionnaire-response"))
        written.extension = nil
        written.apply(writerContext: context)
        let facts = try #require((Self.object(JSONEncoder().encode(written))["extension"] as? [[String: Any]])?.first)
        #expect((facts["extension"] as? [Any])?.count == 8)
        try Self.check(Self.response { response in
            let others = (response["extension"] as? [[String: Any]] ?? []).filter { $0["url"] as? String != Self.writerURL }
            response["extension"] = others + [facts]
        })
    }

    @Test
    func refusesWriterContextBelowTheResponseRootOrAsAModifier() throws {
        let writer = try Self.guideWriterContext()
        let inItem = try Self.response {
            $0["item"] = [["linkId": "body-weight", "extension": [writer]]]
        }
        let inModifier = try Self.response { $0["modifierExtension"] = [writer] }
        #expect(throws: ServerError.self) { try Self.check(inItem) }
        #expect(throws: ServerError.self) { try Self.check(inModifier) }
    }

    @Test(arguments: ["performer", "party"])
    func refusesClientSuppliedPerformerOrParty(field: String) throws {
        let response = try Self.response { $0[field] = $0["subject"] }
        #expect(throws: ServerError.self) { try Self.check(response) }
    }
}
