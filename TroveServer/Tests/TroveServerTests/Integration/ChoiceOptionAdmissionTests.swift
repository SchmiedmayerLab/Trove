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
import TroveAPITypes
@testable import TroveServer
import VaporTesting


/// A questionnaire that publication accepts takes answers that the server accepts, for every type of choice option.
struct ChoiceOptionAdmissionTests {
    /// What a participant answers: one of the two options, or an own text in an open choice.
    private enum Selection: String, CaseIterable {
        case first, second, text

        var type: String { self == .first ? "choice" : "open-choice" }
    }

    /// Two options of one type as JSON values, and the identifiers Grove's form gives them.
    private struct Options {
        let key: String
        let values: [String]
        let identifiers: [String]
    }

    static let instant = Date(timeIntervalSince1970: 1_790_035_200)
    private static let system = "https://options.trove.test/drinks"
    private static let options = [
        Options(
            key: "Coding",
            values: ["coffee", "tea"].map { #"{"system":"\#(system)","code":"\#($0)","display":"\#($0)"}"# },
            identifiers: ["\(system)|coffee", "\(system)|tea"]
        ),
        Options(key: "String", values: [#""Coffee""#, #""Tea""#], identifiers: ["string|Coffee", "string|Tea"]),
        Options(key: "Integer", values: ["1", "2"], identifiers: ["integer|1", "integer|2"]),
        Options(key: "Date", values: [#""2026-01-01""#, #""2026-01-02""#], identifiers: ["date|2026-01-01", "date|2026-01-02"]),
        Options(key: "Time", values: [#""12:00:00""#, #""13:00:00""#], identifiers: ["time|12:00:00", "time|13:00:00"])
    ]

    private static func json(_ value: String) throws -> NSObject {
        try #require(JSONSerialization.jsonObject(with: Data(value.utf8), options: .fragmentsAllowed) as? NSObject)
    }

    /// Every option type once per selection. The first option enables a required follow-up question.
    ///
    /// The own text comes without a condition on its question: the official validator stops without a result when a
    /// condition and the answer have different types.
    private static func questionnaire() -> Data {
        let items = Selection.allCases.flatMap { selection in
            options.map { option in
                let link = "\(selection.rawValue)-\(option.key)"
                let answerOptions = option.values.map { #"{"value\#(option.key)":\#($0)}"# }.joined(separator: ",")
                let question = #"{"linkId":"\#(link)","text":"Selection","type":"\#(selection.type)","answerOption":[\#(answerOptions)]}"#
                return selection == .text ? question : """
                    \(question),
                    {"linkId":"\(link)-reason","text":"Reason","type":"string","required":true,
                     "enableWhen":[{"question":"\(link)","operator":"=","answer\(option.key)":\(option.values[0])}]}
                    """
            }
        }
        return questionnaire(withItems: "[\(items.joined(separator: ","))]")
    }

    /// A questionnaire that publication accepts if it accepts `items`, a JSON list.
    static func questionnaire(withItems items: String) -> Data {
        Data(#"""
            {
              "resourceType": "Questionnaire", "language": "en-US",
              "meta": {"profile": ["https://grovealliance.org/fhir/questionnaire/StructureDefinition/grove-questionnaire"]},
              "extension": [{
                "url": "http://hl7.org/fhir/StructureDefinition/artifact-versionAlgorithm",
                "valueCoding": {"system": "http://hl7.org/fhir/version-algorithm", "code": "semver"}
              }],
              "url": "https://questionnaires.trove.test/fhir/Questionnaire/choice-options", "version": "1.0.0",
              "name": "ChoiceOptions", "title": "Choice options", "status": "active", "subjectType": ["Patient"],
              "item": \#(items)
            }
            """#.utf8)
    }

    private static func response(to questionnaire: Data) throws -> Data {
        var entries: [String: Any] = [:]
        for selection in Selection.allCases {
            for option in options {
                let link = "\(selection.rawValue)-\(option.key)"
                let choice: [String: Any] = switch selection {
                case .first: ["selectedOptions": [option.identifiers[0]]]
                case .second: ["selectedOptions": [option.identifiers[1]]]
                case .text: ["selectedOptions": [String](), "freeTextOtherResponse": "Other"]
                }
                entries[link] = ["value": ["choice": choice], "nestedResponses": [String: Any]()] as [String: Any]
                if selection == .first {
                    entries["\(link)-reason"] = ["value": ["string": ["_0": "Synthetic"]], "nestedResponses": [String: Any]()] as [String: Any]
                }
            }
        }
        return try response(to: questionnaire, entries: entries)
    }

    /// The response the participant app creates with Grove from the published questionnaire and the `entries` of a saved draft.
    static func response(to questionnaire: Data, entries: [String: Any]) throws -> Data {
        let form = try GroveQuestionnaire.Questionnaire(
            JSONDecoder().decode(ModelsR4.Questionnaire.self, from: questionnaire), clock: .fixed(at: instant, in: .gmt)
        )
        let draft = try JSONDecoder().decode(QuestionnaireResponses.Draft.self, from: JSONSerialization.data(withJSONObject: [
            "responsesId": "00000000-0000-0000-0000-000000000001", "questionnaireId": "\(form.id)", "questionnaireVersion": "1.0.0",
            "savedAt": 0, "responses": ["entries": entries]
        ] as [String: Any]))
        let response = try ResourceBuilder().response(
            from: QuestionnaireResponses(questionnaire: form, resuming: draft),
            subject: Reference(identifier: Identifier(system: "https://responses.trove.test/subject", value: "synthetic"), type: "Patient"),
            renderedIn: Locale(identifier: "en-US"),
            authored: instant,
            authoredTimeZone: .gmt
        )
        return try JSONEncoder().encode(response)
    }

    /// Follows one questionnaire from publication to the admission of its answers, and to the check of the pair.
    private static func check(with validator: FHIRValidationClient) async throws {
        let questionnaire = questionnaire()
        let publication = try await QuestionnaireValidationService(validator: validator).validate(bytes: questionnaire, evaluationInstant: instant)
        #expect(publication.status == .valid && publication.evidence != nil, "\(publication.diagnostics)")
        #expect(QuestionnaireValidationService.supportsPublishedItems(questionnaire))

        let response = try response(to: questionnaire)
        let items = try #require((JSONSerialization.jsonObject(with: response) as? [String: Any])?["item"] as? [[String: Any]])
        for option in options {
            for (selection, expected) in [
                (Selection.first, (option.key, option.values[0])), (.second, (option.key, option.values[1])), (.text, ("String", #""Other""#))
            ] {
                let link = "\(selection.rawValue)-\(option.key)"
                let answers = try #require(items.first { $0["linkId"] as? String == link }?["answer"] as? [[String: Any]], "\(link)")
                #expect(answers.count == 1)
                #expect(try answers.first?["value\(expected.0)"] as? NSObject == json(expected.1), "\(link)")
                #expect(items.contains { $0["linkId"] as? String == "\(link)-reason" } == (selection == .first), "\(link)")
            }
        }

        let language = try #require(LanguageTag(rawValue: "en-US"))
        let admission = QuestionnaireResponseValidationService.validateCompletion(
            questionnaire: questionnaire, response: response, language: language
        )
        #expect(admission.status == .valid, "\(admission.diagnostics)")
        _ = try await validator.validateResponseStructure(response)
        let pair = try await QuestionnaireResponseValidationService(validator: validator).validate(questionnaire: questionnaire, response: response)
        #expect(pair.status == .valid, "\(pair.diagnostics)")
    }

    @Test
    func answersToPublishedOptionsPassGroveRules() async throws {
        try await Self.check(with: QuestionnaireWorkerReply.validator())
    }

    @Test(.enabled(if: Environment.get("TROVE_TEST_VALIDATOR_ASSETS") != nil, "Requires the isolated pinned full validator"))
    func fullValidatorAcceptsAnswersToPublishedOptions() async throws {
        try #require(Environment.get("FHIR_VALIDATOR_URL") != nil && Environment.get("FHIR_VALIDATOR_IDENTITY") != nil)
        try await TestApp.withApp { app, _ in
            try await Self.check(with: FHIRValidationClient(application: app))
        }
    }

    /// An extracted answer becomes an observation, which Grove derives from a coded answer only.
    @Test(arguments: [
        (#""valueBoolean":true"#, "valueInteger", "1", true),
        (#""valueCode":"independent""#, "valueString", #""Tea""#, true),
        (#""valueBoolean":false"#, "valueInteger", "1", false),
        (#""valueBoolean":true"#, "valueCoding", #"{"system":"urn:test","code":"tea"}"#, false)
    ])
    func extractedQuestionsNeedCodedOptions(marker: String, key: String, value: String, refused: Bool) async throws {
        var resource = try JSONDecoder().decode(ModelsR4.Questionnaire.self, from: Self.questionnaire())
        let item = """
            {"linkId":"drink","text":"Drink","type":"choice","answerOption":[{"\(key)":\(value)}],
             "extension":[{"url":"\(QuestionnaireExtensionBoundary.observationExtract)",\(marker)}]}
            """
        resource.item = [try JSONDecoder().decode(QuestionnaireItem.self, from: Data(item.utf8))]
        let bytes = try JSONEncoder().encode(resource)
        let result = try await QuestionnaireValidationService(validator: QuestionnaireWorkerReply.validator())
            .validate(bytes: bytes, evaluationInstant: Self.instant)
        let errors = result.diagnostics.filter { $0.severity == .error }
        #expect(errors.map(\.rule) == (refused ? ["choice-option-extraction"] : []))
        #expect(errors.map(\.path) == (refused ? ["Questionnaire.item[0].answerOption[0]"] : []))
        #expect(QuestionnaireValidationService.supportsPublishedItems(bytes) == !refused)
    }

    /// Publication refuses definitions whose answers the form cannot record as stated or the server would refuse.
    @Test(arguments: definitions)
    func answersKeepTheirMeaning(definition: Definition) async throws {
        var resource = try JSONDecoder().decode(ModelsR4.Questionnaire.self, from: Self.questionnaire())
        resource.item = try JSONDecoder().decode([QuestionnaireItem].self, from: Data("[\(definition.items)]".utf8))
        let bytes = try JSONEncoder().encode(resource)
        let result = try await QuestionnaireValidationService(validator: QuestionnaireWorkerReply.validator())
            .validate(bytes: bytes, evaluationInstant: Self.instant)
        let errors = result.diagnostics.filter { $0.severity == .error }
        #expect(errors.map(\.rule) == [definition.rule].compactMap(\.self))
        #expect(errors.map(\.path) == [definition.path].compactMap(\.self))
        #expect(QuestionnaireValidationService.supportsPublishedItems(bytes) == (definition.rule == nil))
    }
}
