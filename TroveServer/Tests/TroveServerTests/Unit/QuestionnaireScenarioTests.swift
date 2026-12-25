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


struct QuestionnaireScenarioTests {
    struct ComparedDose: Sendable {
        let quantity: Components.Schemas.QuestionnaireScenarioQuantity
        let state: Components.Schemas.QuestionnaireScenarioItemState.StatePayload
    }

    private static let ucum = "http://unitsofmeasure.org"

    private static func questionnaire(_ items: [[String: Any]]) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["resourceType": "Questionnaire", "status": "active", "item": items])
    }

    @Test(arguments: try QuestionnaireScenarioFixture.all())
    func sharedFixtureMatches(_ fixture: QuestionnaireScenarioFixture) throws {
        let json = try fixture.json()
        #expect(json["evaluator"] == .string(QuestionnaireScenarios.evaluator))
        let expected = try #require(json["expected"])
        let mismatches = QuestionnaireScenarioFixture.mismatches(expected: expected, actual: try fixture.evaluate(), path: "expected")
        #expect(mismatches.isEmpty, "\(mismatches.joined(separator: "\n"))")
    }

    @Test
    func everySharedFixtureIsEvaluated() throws {
        #expect(try QuestionnaireScenarioFixture.all().count == 10)
    }

    /// Translations change labels, not logic: the bilingual fixtures have the same complete graph in every language.
    @Test(arguments: try MultilingualQuestionnaireFixture.all())
    func translationsDoNotChangeTheGraph(_ fixture: MultilingualQuestionnaireFixture) throws {
        let (graph, results) = try QuestionnaireScenarios.evaluate(try fixture.bytes(), scenarios: [.init(name: "empty", item: [])])
        #expect(graph.complete, "\(graph.diagnostics)")
        #expect(!graph.nodes.isEmpty)
        #expect(results.map(\.complete) == [true])
    }

    @Test(arguments: ["", "[]", #"{"resourceType": "Patient"}"#])
    func unreadableResourceHasAnIncompleteEmptyGraph(_ text: String) throws {
        let scenario = Components.Schemas.QuestionnaireScenario(name: "answers", item: [.init(linkId: "q1", answer: [.init(valueBoolean: true)])])
        let (graph, results) = try QuestionnaireScenarios.evaluate(Data(text.utf8), scenarios: [scenario])
        #expect(!graph.complete)
        #expect(graph.nodes.isEmpty && graph.edges.isEmpty)
        #expect(graph.diagnostics.map(\.rule) == ["fhir-structure"])
        #expect(results.first?.complete == false)
        #expect(results.first?.diagnostics.map(\.rule) == ["answer-item"])
    }

    @Test
    func malformedEnablementKeepsItemsUnevaluated() throws {
        let bytes = try Self.questionnaire([
            ["linkId": "question", "type": "boolean"],
            ["linkId": "bad-list", "type": "string", "enableWhen": ["question": "question"]],
            ["linkId": "bad-behavior", "type": "string", "enableBehavior": true]
        ])
        let (graph, results) = try QuestionnaireScenarios.evaluate(bytes, scenarios: [.init(name: "empty", item: [])])
        #expect(!graph.complete)
        #expect(Set(graph.diagnostics.map(\.rule)) == ["enable-when-value", "enable-behavior-value"])
        let result = try #require(results.first)
        #expect(!result.complete)
        #expect(result.items.map(\.state) == [.enabled, .notEvaluated, .notEvaluated])
    }

    /// A calculated question is read by the answer the response carries, as R4 and SDC define.
    @Test(arguments: [false, true])
    func calculatedQuestionIsReadByItsAnswer(enabled: Bool) throws {
        let expression: [String: Any] = [
            "url": "http://hl7.org/fhir/uv/sdc/StructureDefinition/sdc-questionnaire-calculatedExpression",
            "valueExpression": ["language": "text/fhirpath", "expression": "1"]
        ]
        let bytes = try Self.questionnaire([
            ["linkId": "flag", "type": "boolean"],
            [
                "linkId": "group", "type": "group",
                "enableWhen": [["question": "flag", "operator": "=", "answerBoolean": true]],
                "item": [["linkId": "score", "type": "integer", "extension": [expression]]]
            ],
            ["linkId": "absent", "type": "display", "enableWhen": [["question": "score", "operator": "exists", "answerBoolean": false]]]
        ])
        let scenario = Components.Schemas.QuestionnaireScenario(name: "check", item: [
            .init(linkId: "flag", answer: [.init(valueBoolean: enabled)]),
            .init(linkId: "group", item: [.init(linkId: "score", answer: [.init(valueInteger: 1)])])
        ])
        let (_, results) = try QuestionnaireScenarios.evaluate(bytes, scenarios: [scenario])
        let dependent = try #require(results.first?.items.last)
        let condition = try #require(dependent.conditions.first)
        #expect(dependent.state == (enabled ? .disabled : .enabled))
        #expect(condition.outcome == (enabled ? .notMet : .met))
        #expect(condition.answers.count == (enabled ? 1 : 0))
    }

    /// The exchange contract of Grove has no reference answers, so a condition on one is not evaluated.
    @Test
    func referenceConditionIsReported() throws {
        let bytes = try Self.questionnaire([
            ["linkId": "source", "type": "reference"],
            [
                "linkId": "gated", "type": "display",
                "enableWhen": [["question": "source", "operator": "=", "answerReference": ["reference": "Organization/clinic"]]]
            ]
        ])
        let graph = try QuestionnaireScenarios.evaluate(bytes, scenarios: []).graph
        #expect(graph.diagnostics.map(\.rule) == ["enable-when-not-answerable"])
        #expect(graph.diagnostics.map(\.path) == ["Questionnaire.item[1].enableWhen[0].question"])
    }

    /// Trove reports how Grove compares these answers. Text-only units have no order, and an answer with a comparator
    /// states a bound, which compares with no condition.
    @Test(arguments: [
        ComparedDose(quantity: .init(value: 2, unit: "gram", system: ucum, code: "g"), state: .enabled),
        ComparedDose(quantity: .init(value: 100, system: ucum, code: "mg"), state: .notEvaluated),
        ComparedDose(quantity: .init(value: 2, comparator: ._lt_, system: ucum, code: "g"), state: .notEvaluated),
        ComparedDose(quantity: .init(value: 2, unit: "g"), state: .notEvaluated)
    ])
    func quantityUnitsDecideWhetherAConditionIsEvaluated(compared: ComparedDose) throws {
        let dose = compared.quantity
        let state = compared.state
        let threshold = dose.code != nil ? #"{"value": 1, "system": "http://unitsofmeasure.org", "code": "g"}"# : #"{"value": 1, "unit": "g"}"#
        let questionnaire = Data("""
            {"resourceType": "Questionnaire", "status": "active", "item": [
                {"linkId": "dose", "type": "quantity"},
                {"linkId": "follow-up", "type": "string", "enableWhen": [{"question": "dose", "operator": ">", "answerQuantity": \(threshold)}]}
            ]}
            """.utf8)
        let scenario = Components.Schemas.QuestionnaireScenario(name: "Dose", item: [.init(linkId: "dose", answer: [.init(valueQuantity: dose)])])
        let result = try #require(try QuestionnaireScenarios.evaluate(questionnaire, scenarios: [scenario]).results.first)
        #expect(result.items.map(\.state) == [.enabled, state])
        #expect(result.items[1].conditions.first?.answers == [.init(valueQuantity: dose)])
        #expect(result.complete == (state == .enabled))
    }

    /// An answer that is not a valid FHIR value is reported, and counts as one no condition can compare.
    @Test(arguments: [
        ("date", .init(valueDate: "2023-02-29")), ("date", .init(valueDate: "2024-13")),
        ("dateTime", .init(valueDateTime: "2023-02-29T12:00:00Z")), ("dateTime", .init(valueDateTime: "2024-03-01T12:00:00")),
        ("time", .init(valueTime: "24:00:00")), ("time", .init(valueTime: "07:30")), ("integer", .init(valueInteger: 3_000_000_000))
    ] as [(String, Components.Schemas.QuestionnaireScenarioAnswer)])
    func invalidAnswerValuesAreReported(type: String, answer: Components.Schemas.QuestionnaireScenarioAnswer) throws {
        let bytes = try Self.questionnaire([
            ["linkId": "source", "type": type],
            ["linkId": "gated", "type": "display", "enableWhen": [["question": "source", "operator": "exists", "answerBoolean": true]]]
        ])
        let scenario = Components.Schemas.QuestionnaireScenario(name: "invalid", item: [.init(linkId: "source", answer: [answer])])
        let result = try #require(try QuestionnaireScenarios.evaluate(bytes, scenarios: [scenario]).results.first)
        #expect(result.diagnostics.map(\.rule) == ["answer-value"])
        #expect(result.diagnostics.map(\.path) == ["QuestionnaireResponse.item[0].answer[0].value\(type.prefix(1).uppercased() + type.dropFirst())"])
        #expect(result.items.map(\.state) == [.enabled, .enabled])
        #expect(!result.complete)
    }

    /// A condition quantity whose unit code lacks its system, or that has a comparator, has no outcome, and publication
    /// refuses it.
    @Test(arguments: [
        #"{"value": 1, "code": "g"}"#, #"{"value": 1, "comparator": "<", "system": "http://unitsofmeasure.org", "code": "g"}"#
    ])
    func conditionQuantityWithoutOutcomeIsAnError(threshold: String) throws {
        let questionnaire = Data("""
            {"resourceType": "Questionnaire", "status": "active", "item": [
                {"linkId": "dose", "type": "quantity"},
                {"linkId": "follow-up", "type": "string", "enableWhen": [{"question": "dose", "operator": "=", "answerQuantity": \(threshold)}]}
            ]}
            """.utf8)
        let structure = try QuestionnaireStructure(bytes: questionnaire)
        #expect(structure.enablementFindings.map(\.rule) == ["enable-when-answer"])
        #expect(structure.enablementFindings.map(\.path) == ["Questionnaire.item[1].enableWhen[0].answerQuantity"])
    }

    @Test
    func conditionLimitBelongsToTheQuestionnaire() throws {
        let condition = ["question": "q0", "operator": "exists", "answerBoolean": true] as [String: Any]
        let gated = (1...201).map { index in
            ["linkId": "g\(index)", "type": "display", "enableBehavior": "any", "enableWhen": Array(repeating: condition, count: 100)] as [String: Any]
        }
        #expect(throws: QuestionnaireScenarios.BoundExceeded.questionnaire) {
            try QuestionnaireScenarios.evaluate(try Self.questionnaire([["linkId": "q0", "type": "boolean"]] + gated), scenarios: [])
        }
    }

    /// The longest dependency chain the item limit admits evaluates on a concurrency thread's stack.
    @Test
    func longestDependencyChainEvaluatesInATask() async throws {
        let chain = (0..<QuestionnaireStructure.maximumItems).map { index -> [String: Any] in
            var item: [String: Any] = ["linkId": "q\(index)", "type": "boolean"]
            if index > 0 {
                item["enableWhen"] = [["question": "q\(index - 1)", "operator": "=", "answerBoolean": true]]
            }
            return item
        }
        let bytes = try Self.questionnaire(chain)
        let answers = (0..<QuestionnaireStructure.maximumItems).map {
            Components.Schemas.QuestionnaireScenarioItem(linkId: "q\($0)", answer: [.init(valueBoolean: true)])
        }
        let states = try await Task.detached {
            try QuestionnaireScenarios.evaluate(bytes, scenarios: [.init(name: "chain", item: answers)]).results[0].items.map(\.state)
        }.value
        #expect(states == Array(repeating: .enabled, count: QuestionnaireStructure.maximumItems))
    }

    @Test
    func questionnaireBoundsAreEnforced() throws {
        let wide = try Self.questionnaire((0...QuestionnaireStructure.maximumItems).map { ["linkId": "q\($0)", "type": "string"] })
        #expect(throws: QuestionnaireScenarios.BoundExceeded.questionnaire) {
            try QuestionnaireScenarios.evaluate(wide, scenarios: [])
        }
        var deep: [String: Any] = ["linkId": "leaf", "type": "string"]
        for level in 0..<QuestionnaireStructure.maximumDepth {
            deep = ["linkId": "g\(level)", "type": "group", "item": [deep]]
        }
        #expect(throws: QuestionnaireScenarios.BoundExceeded.questionnaire) {
            try QuestionnaireScenarios.evaluate(try Self.questionnaire([deep]), scenarios: [])
        }
        let limit = try Self.questionnaire((1..<QuestionnaireStructure.maximumItems).map { ["linkId": "q\($0)", "type": "string"] })
        #expect(try QuestionnaireScenarios.evaluate(limit, scenarios: []).graph.complete)
    }

    @Test
    func scenarioInstanceBoundIsEnforced() throws {
        let group: [String: Any] = ["linkId": "group", "type": "group", "repeats": true, "item": (0..<10).map { ["linkId": "q\($0)", "type": "string"] }]
        let bytes = try Self.questionnaire([group])
        let instances = QuestionnaireScenarios.maximumInstances / 11 + 1
        let scenario = Components.Schemas.QuestionnaireScenario(name: "many", item: Array(repeating: .init(linkId: "group"), count: instances))
        #expect(throws: QuestionnaireScenarios.BoundExceeded.scenario("many")) {
            try QuestionnaireScenarios.evaluate(bytes, scenarios: [.init(name: "few", item: []), scenario])
        }
    }

    @Test
    func resultsFollowRequestOrderAndRepeatExactly() throws {
        let fixture = try #require(try QuestionnaireScenarioFixture.all().first { $0.file == "nested-all-any.json" })
        let first = try fixture.evaluate()
        #expect(try fixture.evaluate() == first)
        #expect(first["scenarios"]?.array?.compactMap { $0["name"]?.string } == ["cough and rash, mild", "fever, severe", "only cough, severe"])
    }
}
