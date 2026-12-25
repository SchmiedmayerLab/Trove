// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import Testing
import TroveAPITypes
@testable import TroveServer


/// Verifies the participant completion gate against the signed Questionnaire guide.
struct GuidePairTaskAdmissionTests {
    struct Example: Sendable {
        let answers: [String]
        let includesFollowUp: Bool
        let rule: String?
    }

    private static let decimalPlaceholder = "raw-decimal-answer"

    private static var decimalItem: [String: Any] {
        [
            "linkId": "weight", "text": "Weight", "type": "decimal",
            "extension": [["url": "http://hl7.org/fhir/StructureDefinition/maxDecimalPlaces", "valueInteger": 1]]
        ]
    }

    private static func check(
        definition: [[String: Any]], items: [[String: Any]], decimal: String? = nil, retained: Bool = false
    ) throws -> QuestionnaireResponseValidationService.Result {
        var questionnaire = try #require(
            try JSONSerialization.jsonObject(with: QuestionnaireResponseValidationTests.questionnaire()) as? [String: Any]
        )
        var response = try #require(
            try JSONSerialization.jsonObject(with: QuestionnaireResponseValidationTests.response()) as? [String: Any]
        )
        questionnaire["item"] = definition
        response["item"] = items
        let instrumentBytes = try JSONSerialization.data(withJSONObject: questionnaire, options: [.sortedKeys])
        var responseBytes = try JSONSerialization.data(withJSONObject: response, options: [.sortedKeys])
        if let decimal {
            let text = String(decoding: responseBytes, as: UTF8.self)
            let marker = "\"\(decimalPlaceholder)\""
            try #require(text.components(separatedBy: marker).count == 2)
            responseBytes = Data(text.replacingOccurrences(of: marker, with: decimal).utf8)
        }
        let language = try #require(LanguageTag(rawValue: "de"))
        let result = if retained {
            QuestionnaireResponseValidationService.validateRetainedCompletion(
                questionnaire: instrumentBytes, response: responseBytes, language: language
            )
        } else {
            QuestionnaireResponseValidationService.validateCompletion(
                questionnaire: instrumentBytes, response: responseBytes, language: language
            )
        }
        #expect(result.questionnaireSHA256 == FHIRValidationClient.digest(instrumentBytes))
        #expect(result.responseSHA256 == FHIRValidationClient.digest(responseBytes))
        return result
    }

    @Test(arguments: [
        ("79.9", true), ("79.90", false), ("7.990e1", false), ("7990E-1", true), ("79.91", false)
    ])
    func completionChecksTheOriginalDecimalScale(token: String, isValid: Bool) throws {
        let result = try Self.check(
            definition: [Self.decimalItem],
            items: [["linkId": "weight", "answer": [["valueDecimal": Self.decimalPlaceholder]]]],
            decimal: token
        )
        #expect(result.status == (isValid ? .valid : .invalid))
        let errors = result.diagnostics.filter { $0.severity == .error }
        #expect(errors.map(\.rule) == (isValid ? [] : ["answerDecimalPlaces"]))
        #expect(errors.map(\.path) == (isValid ? [] : ["QuestionnaireResponse.item[0].answer[0]"]))
    }

    @Test
    func completionChecksTheOriginalDecimalScaleOnlyWhenALimitIsPublished() throws {
        var item = Self.decimalItem
        item["extension"] = nil
        let result = try Self.check(
            definition: [item],
            items: [["linkId": "weight", "answer": [["valueDecimal": Self.decimalPlaceholder]]]],
            decimal: "79.90"
        )
        #expect(result.status == .valid)
    }

    @Test
    func retainedCompletionKeepsTheHistoricallyAcceptedDecimalSpelling() throws {
        let items: [[String: Any]] = [["linkId": "weight", "answer": [["valueDecimal": Self.decimalPlaceholder]]]]
        let retained = try Self.check(definition: [Self.decimalItem], items: items, decimal: "79.00", retained: true)
        #expect(retained.status == .valid)
        let fresh = try Self.check(definition: [Self.decimalItem], items: items, decimal: "79.00")
        #expect(fresh.status == .invalid)
        #expect(fresh.diagnostics.filter { $0.severity == .error }.map(\.rule) == ["answerDecimalPlaces"])
        #expect(fresh.responseSHA256 == retained.responseSHA256)
    }

    @Test
    func retainedCompletionKeepsTheNewlyAcceptedDecimalSpelling() throws {
        let items: [[String: Any]] = [["linkId": "weight", "answer": [["valueDecimal": Self.decimalPlaceholder]]]]
        let fresh = try Self.check(definition: [Self.decimalItem], items: items, decimal: "79.9")
        let retained = try Self.check(definition: [Self.decimalItem], items: items, decimal: "79.9", retained: true)
        #expect(fresh.status == .valid)
        #expect(retained.status == .valid)
        #expect(retained.responseSHA256 == fresh.responseSHA256)
    }

    @Test(arguments: [false, true])
    func completionChecksTheOriginalDecimalScaleWithoutRemovingOtherTypedErrors(retained: Bool) throws {
        let required: [String: Any] = ["linkId": "note", "text": "Note", "type": "string", "required": true]
        let result = try Self.check(
            definition: [Self.decimalItem, required],
            items: [["linkId": "weight", "answer": [["valueDecimal": Self.decimalPlaceholder]]]],
            decimal: "79.9",
            retained: retained
        )
        #expect(result.status == .invalid)
        #expect(result.diagnostics.filter { $0.severity == .error }.map(\.rule) == ["requiredItem"])
    }

    @Test
    func completionChecksTheOriginalDecimalScaleFailingClosedOnDuplicateMembers() throws {
        let result = try Self.check(
            definition: [Self.decimalItem],
            items: [["linkId": "weight", "answer": [["valueDecimal": Self.decimalPlaceholder]]]],
            decimal: #"79.9, "valueDecimal":79.9"#
        )
        #expect(result.status == .invalid)
        #expect(result.diagnostics.contains {
            $0.severity == .error && $0.rule == "fhir-structure" && $0.path == "QuestionnaireResponse"
        })
    }

    @Test
    func completionFindsWrittenScaleInAnAnswerInsideAGroup() throws {
        let prior: [String: Any] = ["linkId": "prior", "text": "Prior", "type": "boolean"]
        let question: [String: Any] = [
            "linkId": "recorded", "text": "Recorded", "type": "boolean", "item": [Self.decimalItem]
        ]
        let group: [String: Any] = ["linkId": "visit", "text": "Visit", "type": "group", "item": [question]]
        let weight: [String: Any] = ["linkId": "weight", "answer": [["valueDecimal": Self.decimalPlaceholder]]]
        let answered: [String: Any] = ["linkId": "recorded", "answer": [["valueBoolean": true, "item": [weight]]]]
        let result = try Self.check(
            definition: [prior, group],
            items: [
                ["linkId": "prior", "answer": [["valueBoolean": false]]],
                ["linkId": "visit", "item": [answered]]
            ],
            decimal: "79.90"
        )
        #expect(result.status == .invalid)
        let errors = result.diagnostics.filter { $0.severity == .error }
        #expect(errors.map(\.rule) == ["answerDecimalPlaces"])
        #expect(errors.map(\.path) == ["QuestionnaireResponse.item[1].item[0].answer[0].item[0].answer[0]"])
    }

    @Test
    func completionFindsWrittenScaleInAnAnswerInsideARepeatedGroup() throws {
        let question: [String: Any] = [
            "linkId": "recorded", "text": "Recorded", "type": "boolean", "item": [Self.decimalItem]
        ]
        let group: [String: Any] = ["linkId": "visit", "text": "Visit", "type": "group", "repeats": true, "item": [question]]
        let weight: [String: Any] = ["linkId": "weight", "answer": [["valueDecimal": Self.decimalPlaceholder]]]
        let answered: [String: Any] = ["linkId": "recorded", "answer": [["valueBoolean": true, "item": [weight]]]]
        let result = try Self.check(
            definition: [group],
            items: [
                ["linkId": "visit", "item": [["linkId": "recorded", "answer": [["valueBoolean": false]]]]],
                ["linkId": "visit", "item": [answered]]
            ],
            decimal: "79.90"
        )
        #expect(result.status == .invalid)
        let errors = result.diagnostics.filter { $0.severity == .error }
        #expect(errors.map(\.rule) == ["answerDecimalPlaces"])
        #expect(errors.map(\.path) == ["QuestionnaireResponse.item[1].item[0].answer[0].item[0].answer[0]"])
    }

    @Test(arguments: [
        Example(answers: ["a", "b"], includesFollowUp: false, rule: nil),
        Example(answers: ["a", "b"], includesFollowUp: true, rule: "itemDisabled"),
        Example(answers: ["b"], includesFollowUp: false, rule: "requiredItem"),
        Example(answers: ["b"], includesFollowUp: true, rule: nil),
        Example(answers: [], includesFollowUp: true, rule: nil),
        Example(answers: [], includesFollowUp: false, rule: "requiredItem")
    ])
    func inequalityUsesAllAnswersOfOneOccurrence(example: Example) throws {
        let system = "https://measurements.trove.test/answer-options"
        let definition: [[String: Any]] = [
            [
                "linkId": "source",
                "text": "Source",
                "type": "choice",
                "repeats": true,
                "answerOption": ["a", "b"].map { ["valueCoding": ["system": system, "code": $0]] }
            ],
            [
                "linkId": "follow-up",
                "text": "Follow-up",
                "type": "string",
                "required": true,
                "enableWhen": [["question": "source", "operator": "!=", "answerCoding": ["system": system, "code": "a"]]]
            ]
        ]
        var items: [[String: Any]] = example.answers.isEmpty ? [] : [
            ["linkId": "source", "answer": example.answers.map { ["valueCoding": ["system": system, "code": $0]] }]
        ]
        if example.includesFollowUp {
            items.append(["linkId": "follow-up", "answer": [["valueString": "Answered"]]])
        }
        let result = try Self.check(definition: definition, items: items)
        if let rule = example.rule {
            #expect(result.status == .invalid)
            #expect(result.diagnostics.contains { $0.rule == rule }, "\(result.diagnostics)")
        } else {
            #expect(result.status == .valid, "\(result.diagnostics)")
        }
    }
}


extension GuidePairTaskAdmissionTests {
    @Test(arguments: [true, false])
    func inequalityHoldsForADisabledQuestion(includesFollowUp: Bool) throws {
        let definition: [[String: Any]] = [
            ["linkId": "gate", "text": "Gate", "type": "boolean"],
            [
                "linkId": "source", "text": "Source", "type": "boolean",
                "enableWhen": [["question": "gate", "operator": "=", "answerBoolean": true]]
            ],
            [
                "linkId": "follow-up", "text": "Follow-up", "type": "string", "required": true,
                "enableWhen": [["question": "source", "operator": "!=", "answerBoolean": true]]
            ]
        ]
        var items: [[String: Any]] = [["linkId": "gate", "answer": [["valueBoolean": false]]]]
        if includesFollowUp {
            items.append(["linkId": "follow-up", "answer": [["valueString": "Answered"]]])
        }
        let result = try Self.check(definition: definition, items: items)
        #expect(result.status == (includesFollowUp ? .valid : .invalid), "\(result.diagnostics)")
        #expect(result.diagnostics.contains { $0.rule == "requiredItem" } == !includesFollowUp)
    }

    // Grove compares integer and decimal answers numerically, as FHIR R4 does: 80.0 meets `= 80`.
    @Test
    func completionRequiresAFollowUpEnabledByAnIntegerConditionOnADecimalAnswer() throws {
        let result = try Self.check(
            definition: [
                ["linkId": "source", "text": "Source", "type": "decimal"],
                [
                    "linkId": "follow-up",
                    "text": "Follow-up",
                    "type": "string",
                    "required": true,
                    "enableWhen": [["question": "source", "operator": "=", "answerInteger": 80]]
                ]
            ],
            items: [["linkId": "source", "answer": [["valueDecimal": 80.0]]]]
        )
        #expect(result.status == .invalid)
        #expect(result.diagnostics.contains { $0.rule == "requiredItem" }, "\(result.diagnostics)")
        #expect(!result.diagnostics.contains { $0.rule == "enableWhenEvaluation" })
    }
    // Quantities in different units have no order, and FHIR does not convert them.
    @Test
    func completionRefusesAConditionItCannotDecide() throws {
        func weight(_ value: Int, code: String = "kg") -> [String: Any] {
            ["value": value, "system": "http://unitsofmeasure.org", "code": code]
        }
        for (answer, status, rule) in [
            (weight(90, code: "[lb_av]"), ValidationStatus.incomplete, "enableWhenEvaluation"),
            (weight(90), .invalid, "requiredItem")
        ] {
            let result = try Self.check(
                definition: [
                    ["linkId": "source", "text": "Source", "type": "quantity"],
                    [
                        "linkId": "follow-up",
                        "text": "Follow-up",
                        "type": "string",
                        "required": true,
                        "enableWhen": [["question": "source", "operator": ">", "answerQuantity": weight(80)]]
                    ]
                ],
                items: [["linkId": "source", "answer": [["valueQuantity": answer]]]]
            )
            #expect(result.status == status)
            #expect(result.diagnostics.contains { $0.rule == rule }, "\(result.diagnostics)")
        }
    }
}
