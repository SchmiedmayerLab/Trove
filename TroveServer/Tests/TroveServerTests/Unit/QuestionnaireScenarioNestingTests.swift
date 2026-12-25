//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import Testing
import TroveAPIServer
@testable import TroveServer


/// Items nested beneath a question, which the participant app shows only once the question has an answer.
struct QuestionnaireScenarioNestingTests {
    typealias Item = Components.Schemas.QuestionnaireScenarioItem
    typealias ItemState = Components.Schemas.QuestionnaireScenarioItemState

    private static var enableWhenExpression: [String: Any] {
        [
            "url": "http://hl7.org/fhir/uv/sdc/StructureDefinition/sdc-questionnaire-enableWhenExpression",
            "valueExpression": ["language": "text/fhirpath", "expression": "true"]
        ]
    }

    private static func questionnaire(_ items: [[String: Any]]) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["resourceType": "Questionnaire", "status": "active", "item": items])
    }

    private static func evaluate(
        _ items: [[String: Any]], answers: [Item] = []
    ) throws -> Components.Schemas.QuestionnaireScenarioResult {
        try #require(try QuestionnaireScenarios.evaluate(try questionnaire(items), scenarios: [.init(name: "check", item: answers)]).results.first)
    }

    private static func answer(_ linkId: String, _ value: Bool) -> Item {
        .init(linkId: linkId, answer: [.init(valueBoolean: value)])
    }

    private static func condition(_ question: String, is value: Bool) -> [[String: Any]] {
        [["question": question, "operator": "=", "answerBoolean": value]]
    }

    private static func display(_ linkId: String, control: String?) -> [String: Any] {
        var item: [String: Any] = ["linkId": linkId, "type": "display", "text": "Text"]
        if let control {
            item["extension"] = [
                [
                    "url": "http://hl7.org/fhir/StructureDefinition/questionnaire-itemControl",
                    "valueCodeableConcept": ["coding": [["system": "http://hl7.org/fhir/questionnaire-item-control", "code": control]]]
                ]
            ]
        }
        return item
    }

    /// The participant app shows an item beneath a question only once the question has an answer, whatever the item's own condition says.
    @Test(arguments: [false, true])
    func itemBeneathAQuestionNeedsItsAnswer(answered: Bool) throws {
        let bytes = try Self.questionnaire([
            [
                "linkId": "smokes", "type": "boolean",
                "item": [
                    ["linkId": "reason", "type": "string", "enableWhen": [["question": "smokes", "operator": "exists", "answerBoolean": false]]],
                    ["linkId": "details", "type": "group", "item": [["linkId": "years", "type": "integer"]]]
                ]
            ]
        ])
        let answers = answered ? [Components.Schemas.QuestionnaireScenarioItem(linkId: "smokes", answer: [.init(valueBoolean: true)])] : []
        let result = try #require(try QuestionnaireScenarios.evaluate(bytes, scenarios: [.init(name: "check", item: answers)]).results.first)
        #expect(result.complete)
        #expect(result.items.map(\.linkId) == ["smokes", "reason", "details", "years"])
        #expect(result.items.map(\.state) == (answered ? [.enabled, .disabled, .enabled, .enabled] : [.enabled, .disabled, .disabled, .disabled]))
        #expect(result.items.map(\.reason) == (answered
            ? [.unconditional, .conditionsNotMet, .unconditional, .unconditional]
            : [.unconditional, .parentUnanswered, .parentUnanswered, .ancestorDisabled]))
        // The condition still reads the parent, although its outcome does not decide the state.
        #expect(result.items[1].conditions.map(\.outcome) == [answered ? .notMet : .met])
    }

    @Test
    func disabledParentDecidesBeforeItsMissingAnswer() throws {
        let result = try Self.evaluate([
            ["linkId": "gate", "type": "boolean"],
            [
                "linkId": "parent", "type": "boolean", "enableWhen": Self.condition("gate", is: true),
                "item": [["linkId": "child", "type": "string"], Self.display("help", control: "help")]
            ]
        ])
        #expect(result.items.map(\.state) == [.enabled, .disabled, .disabled, .disabled])
        #expect(result.items.map(\.reason) == [.unconditional, .conditionsNotMet, .ancestorDisabled, .ancestorDisabled])
    }

    /// Without an answer the item is not shown, whether or not the question is.
    @Test(arguments: [false, true])
    func parentWithUnknownEnablement(answered: Bool) throws {
        let result = try Self.evaluate(
            [
                [
                    "linkId": "parent", "type": "boolean", "extension": [Self.enableWhenExpression],
                    "item": [["linkId": "child", "type": "string"], Self.display("help", control: "help")]
                ]
            ],
            answers: answered ? [Self.answer("parent", true)] : []
        )
        #expect(result.items.map(\.state) == [.notEvaluated, answered ? .notEvaluated : .disabled, .notEvaluated])
        #expect(result.items.map(\.reason)
            == [.expressionNotEvaluated, answered ? .ancestorNotEvaluated : .parentUnanswered, .ancestorNotEvaluated])
        #expect(!result.complete)
    }

    /// An item whose own enablement cannot be evaluated is still known to be disabled while its question has no answer.
    @Test(arguments: [false, true])
    func itemsWithUnknownEnablementNeedTheAnswer(answered: Bool) throws {
        let result = try Self.evaluate(
            [
                [
                    "linkId": "parent", "type": "boolean",
                    "item": [
                        ["linkId": "expression", "type": "string", "extension": [Self.enableWhenExpression]],
                        ["linkId": "first", "type": "boolean", "enableWhen": Self.condition("second", is: true)],
                        ["linkId": "second", "type": "boolean", "enableWhen": Self.condition("first", is: true)],
                        ["linkId": "invalid", "type": "string", "enableBehavior": "some"]
                    ]
                ]
            ],
            answers: answered ? [Self.answer("parent", true)] : []
        )
        let children = result.items.dropFirst()
        #expect(children.allSatisfy { $0.state == (answered ? .notEvaluated : .disabled) })
        let reasons: [ItemState.ReasonPayload] = answered
            ? [.expressionNotEvaluated, .dependencyCycle, .dependencyCycle, .conditionNotEvaluated]
            : Array(repeating: .parentUnanswered, count: 4)
        #expect(children.map(\.reason) == reasons)
        #expect(result.complete == !answered)
    }

    /// An answer of another type does not count, but the question has an answer, so the nested item is shown.
    @Test
    func unreadableAnswerStillAnswersTheQuestion() throws {
        let result = try Self.evaluate(
            [["linkId": "parent", "type": "boolean", "item": [["linkId": "child", "type": "string"]]]],
            answers: [.init(linkId: "parent", answer: [.init(valueString: "yes")])]
        )
        #expect(result.items.map(\.reason) == [.unconditional, .unconditional])
        #expect(result.diagnostics.map(\.rule) == ["answer-type"])
        #expect(!result.complete)
    }

    @Test
    func eachGroupInstanceUsesItsOwnAnswer() throws {
        let result = try Self.evaluate(
            [
                [
                    "linkId": "visit", "type": "group", "repeats": true,
                    "item": [["linkId": "parent", "type": "boolean", "item": [["linkId": "child", "type": "string"]]]]
                ]
            ],
            answers: [.init(linkId: "visit", item: [Self.answer("parent", false)]), .init(linkId: "visit")]
        )
        let children = result.items.filter { $0.linkId == "child" }
        #expect(children.map { $0.instance.first?.index } == [0, 1])
        #expect(children.map(\.state) == [.enabled, .disabled])
        #expect(children.map(\.reason) == [.unconditional, .parentUnanswered])
    }

    /// A condition elsewhere reads the nested item as unanswered instead of failing to find it.
    @Test
    func conditionReadsTheDisabledItem() throws {
        let result = try Self.evaluate([
            ["linkId": "parent", "type": "boolean", "item": [["linkId": "child", "type": "boolean"]]],
            ["linkId": "absent", "type": "display", "enableWhen": [["question": "child", "operator": "exists", "answerBoolean": false]]],
            ["linkId": "present", "type": "display", "enableWhen": Self.condition("child", is: true)]
        ])
        #expect(result.complete)
        #expect(result.items.map(\.state) == [.enabled, .disabled, .enabled, .disabled])
        #expect(result.items.map(\.reason) == [.unconditional, .parentUnanswered, .conditionsMet, .conditionsNotMet])
        #expect(result.items[2].conditions.map(\.questionInstance) == [result.items[1].instance])
    }

    /// A display beneath a question, such as its help text, is shown with it, also before an answer, while its own
    /// conditions hold. A group beneath the question waits for an answer.
    @Test(arguments: [false, true])
    func helpTextFollowsItsQuestion(answered: Bool) throws {
        var conditional = Self.display("conditional-help", control: "help")
        conditional["enableWhen"] = Self.condition("parent", is: false)
        var unlessYes = Self.display("unless-yes", control: "help")
        unlessYes["enableWhen"] = [["question": "parent", "operator": "!=", "answerBoolean": true]]
        let result = try Self.evaluate(
            [
                [
                    "linkId": "parent", "type": "boolean",
                    "item": [
                        Self.display("help", control: "help"),
                        Self.display("help-button", control: "help-button"),
                        conditional,
                        unlessYes,
                        Self.display("plain", control: nil),
                        Self.display("flyover", control: "flyover"),
                        ["linkId": "group", "type": "group", "item": [Self.display("group-help", control: "help")]]
                    ]
                ]
            ],
            answers: answered ? [Self.answer("parent", true)] : []
        )
        #expect(result.complete)
        let needsAnswer: ItemState.StatePayload = answered ? .enabled : .disabled
        let expected: [String: ItemState.StatePayload] = [
            "parent": .enabled, "help": .enabled, "help-button": .enabled, "conditional-help": .disabled,
            "unless-yes": answered ? .disabled : .enabled,
            "plain": .enabled, "flyover": .enabled, "group": needsAnswer, "group-help": needsAnswer
        ]
        #expect(Dictionary(uniqueKeysWithValues: result.items.map { ($0.linkId ?? "", $0.state) }) == expected)
        #expect(result.items[1...3].map(\.reason) == [.unconditional, .unconditional, .conditionsNotMet])
    }

    /// A review is accepted only when it states that the nested item is not shown before its question is answered.
    @Test
    func authoringReviewExpectsTheItemToBeDisabled() throws {
        let bytes = try Self.questionnaire([["linkId": "parent", "type": "boolean", "item": [["linkId": "child", "type": "string"]]]])
        func scenario(child: Components.Schemas.AuthoringBehavior.StatePayload) -> Components.Schemas.AuthoringScenario {
            .init(name: "Expects \(child)", response: #"{"resourceType": "QuestionnaireResponse"}"#, expected: [
                .init(path: "Questionnaire.item[0]", instance: [], state: .enabled),
                .init(path: "Questionnaire.item[0].item[0]", instance: [.init(path: "Questionnaire.item[0]", index: 0)], state: child)
            ])
        }
        #expect(try AuthoringBehaviorReview.evaluate([scenario(child: .disabled), scenario(child: .enabled)], questionnaire: bytes) == [true, false])
    }
}
