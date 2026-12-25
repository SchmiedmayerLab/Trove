//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import Testing
@testable import TroveServer


/// The conditions publication refuses, which Grove decides.
struct QuestionnaireConditionPublicationTests {
    private static func validate(_ bytes: Data) async throws -> QuestionnaireValidationService.Result {
        try await QuestionnaireValidationService(validator: QuestionnaireWorkerReply.validator(status: .valid, diagnostics: []))
            .validate(bytes: bytes, evaluationInstant: Date(timeIntervalSince1970: 1_790_035_200))
    }

    private static func resource(items: Any) throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "resourceType": "Questionnaire",
            "language": "en-US",
            "meta": ["profile": ["https://grovealliance.org/fhir/questionnaire/StructureDefinition/grove-questionnaire"]],
            "url": "https://example.org/fhir/Questionnaire/synthetic-conditions",
            "version": "1.0.0", "status": "active", "subjectType": ["Patient"],
            "item": items
        ] as [String: Any])
    }

    /// The guide's conditions that a form filler refuses, and similar ones that it accepts. Publication reports every refused
    /// one at its condition, with the item's linkId, also when the resource is no longer valid FHIR.
    @Test
    func publicationReportsTheConditionsGroveCannotEvaluate() async throws {
        let rules: [String: (rule: String, message: String)] = [
            "answer-type": ("enable-when-type", "cannot be compared"),
            "answer-unordered": ("enable-when-operator-type", "have no order"),
            "answer-incomplete": ("enable-when-answer", "no code or value"),
            "answer-unreadable": ("enable-when-answer", "one valid answer"),
            "unit-code-without-system": ("enable-when-answer", "unit code without a system"),
            "quantity-comparator": ("enable-when-answer", "has a comparator"),
            "other-unit": ("enable-when-unit", "same coded unit")
        ]
        let url = QuestionnaireScenarioFixture.directory.appending(path: "../refused-conditions.json")
        let fixture = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let cases = try #require(fixture["refusedConditionCases"] as? [[String: Any]])
        #expect(Set(cases.compactMap { $0["refused"] as? [[String: Any]] }.joined().flatMap { $0["reasons"] as? [String] ?? [] }) == Set(rules.keys))
        for entry in cases {
            let id = try #require(entry["id"] as? String)
            let bytes = try Self.resource(items: #require(entry["items"]))
            let refused = try #require(entry["refused"] as? [[String: Any]])
            let result = try await Self.validate(bytes)
            #expect(result.status == (refused.isEmpty ? .valid : .invalid), "\(id): \(result.diagnostics)")
            #expect((result.evidence == nil) == !refused.isEmpty, "\(id)")
            #expect(QuestionnaireValidationService.supportsPublishedItems(bytes) == refused.isEmpty, "\(id)")
            let errors = result.diagnostics.filter { $0.severity == .error && $0.rule.hasPrefix("enable-when") }
            #expect(errors.count == refused.reduce(0) { $0 + (($1["reasons"] as? [String])?.count ?? 0) }, "\(id): \(errors)")
            let items = try QuestionnaireStructure(bytes: bytes).items
            for expected in refused {
                let linkId = try #require(expected["linkId"] as? String)
                let path = try #require(items.first { $0.linkId == linkId }?.path)
                for reason in try #require(expected["reasons"] as? [String]) {
                    let finding = try #require(rules[reason])
                    #expect(errors.contains {
                        $0.rule == finding.rule && $0.path.hasPrefix("\(path).enableWhen[")
                            && $0.message.hasPrefix("Item '\(linkId)': ") && $0.message.contains(finding.message)
                    }, "\(id) \(reason): \(errors)")
                }
            }
        }
    }

    /// A choice takes the types its options use, in conditions as in answers; an open choice also takes a string.
    @Test(arguments: [
        ("choice", #"{"valueString":"tea"}"#, #""answerString":"tea""#, true),
        ("choice", #"{"valueString":"tea"}"#, #""answerInteger":1"#, false),
        ("choice", #"{"valueInteger":1}"#, #""answerInteger":1"#, true),
        ("open-choice", #"{"valueInteger":1}"#, #""answerString":"tea""#, true),
        ("open-choice", #"{"valueInteger":1}"#, #""answerDate":"2026-01-01""#, false)
    ])
    func conditionsOnChoicesFollowTheOptions(type: String, option: String, answer: String, accepted: Bool) async throws {
        let items = try JSONSerialization.jsonObject(with: Data("""
            [{"linkId":"drink","text":"Drink","type":"\(type)","answerOption":[\(option)]},
             {"linkId":"cups","text":"Cups","type":"integer","enableWhen":[{"question":"drink","operator":"=",\(answer)}]}]
            """.utf8))
        let result = try await Self.validate(Self.resource(items: items))
        #expect(result.status == (accepted ? .valid : .invalid), "\(result.diagnostics)")
        #expect(result.diagnostics.map(\.rule) == (accepted ? [] : ["enable-when-type"]))
        #expect(result.diagnostics.map(\.path) == (accepted ? [] : ["Questionnaire.item[1].enableWhen[0]"]))
        #expect(result.diagnostics.allSatisfy { $0.message.hasPrefix("Item 'cups': ") })
    }
}
