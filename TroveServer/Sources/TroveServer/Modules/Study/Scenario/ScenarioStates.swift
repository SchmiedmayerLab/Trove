//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import GroveQuestionnaireFHIR
import TroveAPIServer


/// One scenario's report, from the enablement Grove determines for its answers.
///
/// Grove decides which answers count, which items are enabled and which answers each condition reads; this type finds
/// the scenario's answers by the paths Grove names and words the findings.
struct ScenarioStates {
    typealias Item = Components.Schemas.QuestionnaireScenarioItem
    typealias Answer = Components.Schemas.QuestionnaireScenarioAnswer
    typealias ItemState = Components.Schemas.QuestionnaireScenarioItemState
    typealias Instance = Components.Schemas.QuestionnaireScenarioInstance
    typealias Occurrence = QuestionnaireEnablement.Occurrence

    struct BoundExceeded: Error {}

    private static let unknownItem = "No item with this linkId belongs here."

    /// The rule and message of each kind of answer problem.
    private static let findings: [QuestionnaireEnablement.AnswerProblem.Kind: (rule: String, message: String)] = [
        .itemUnknown: ("answer-item", unknownItem),
        .instanceRepeated: ("answer-repeats", "The group does not repeat; only its first instance counts."),
        .itemDuplicate: ("answer-duplicate", "The item appears more than once here; only the first counts."),
        .answerOnGroup: ("answer-on-group", "A group has no answers."),
        .itemsOutsideAnswer: ("answer-nesting", "Items under a question belong in its answer."),
        .notAnswerable: ("answer-not-answerable", "This item has no answers."),
        .valueCount: ("answer-value", "An answer needs exactly one value."),
        .answerType: ("answer-type", "The value does not answer an item of this type."),
        .answerRepeated: ("answer-repeats", "The question does not repeat; only its first answer counts."),
        .valueInvalid: ("answer-value", "The value is not a valid FHIR value, so no condition can compare it."),
        .itemsNotEvaluated: ("answer-item", "Items under an answer that does not count are not evaluated.")
    ]

    private let structure: QuestionnaireStructure
    private let occurrences: [Occurrence]
    /// The scenario's answers without nested items, by their path, which Grove's paths name.
    private let answers: [String: Answer]
    private(set) var states: [ItemState] = []
    private(set) var diagnostics: [ValidationDiagnostic] = []

    /// Throws ``BoundExceeded`` when the answers place more than `limit` item instances.
    init(_ scenario: [Item], structure: QuestionnaireStructure, limit: Int, budget: inout ScenarioReportBudget) throws {
        self.structure = structure
        answers = Self.answers(in: scenario, path: "QuestionnaireResponse")
        if let enablement = structure.enablement {
            let evaluation: QuestionnaireEnablement.Evaluation
            do {
                evaluation = try enablement.evaluate(answers: JSONEncoder().encode(scenario), maximumOccurrences: limit)
            } catch QuestionnaireEnablement.EvaluationError.tooManyOccurrences {
                throw BoundExceeded()
            }
            occurrences = evaluation.occurrences
            diagnostics = evaluation.answerProblems.map(Self.finding)
        } else {
            // Without a readable Questionnaire, no item belongs anywhere.
            occurrences = []
            diagnostics = scenario.indices.map { .trove("answer-item", path: "QuestionnaireResponse.item[\($0)]", message: Self.unknownItem) }
        }
        try budget.reserveOccurrences(occurrences.count)
        try budget.reserveConditions(occurrences.reduce(0) { $0 + $1.conditions.count })
        for diagnostic in diagnostics { try budget.reserveDiagnostic(diagnostic) }
        try evaluate(budget: &budget)
    }

    private static func answers(in items: [Item], path: String) -> [String: Answer] {
        var found: [String: Answer] = [:]
        for (position, item) in items.enumerated() {
            let itemPath = "\(path).item[\(position)]"
            found.merge(answers(in: item.item ?? [], path: itemPath)) { first, _ in first }
            for (index, answer) in (item.answer ?? []).enumerated() {
                let answerPath = "\(itemPath).answer[\(index)]"
                var stripped = answer
                stripped.item = nil
                found[answerPath] = stripped
                found.merge(answers(in: answer.item ?? [], path: answerPath)) { first, _ in first }
            }
        }
        return found
    }

    private static func finding(_ problem: QuestionnaireEnablement.AnswerProblem) -> ValidationDiagnostic {
        let finding = findings[problem.kind] ?? ("answer-item", unknownItem)
        return .trove(finding.rule, path: problem.path, message: finding.message)
    }

    private static func reason(_ reason: Occurrence.Reason) -> ItemState.ReasonPayload {
        switch reason {
        case .unconditional: .unconditional
        case .conditionsMet: .conditionsMet
        case .conditionsNotMet: .conditionsNotMet
        case .ancestorDisabled: .ancestorDisabled
        case .parentUnanswered: .parentUnanswered
        case .ancestorUnknown: .ancestorNotEvaluated
        case .conditionUnknown: .conditionNotEvaluated
        case .expressionUnknown: .expressionNotEvaluated
        case .dependencyCycle: .dependencyCycle
        }
    }

    /// The item states, reserving each part of the report before it is built.
    private mutating func evaluate(budget: inout ScenarioReportBudget) throws {
        var instances: [[Instance]] = []
        for occurrence in occurrences {
            instances.append(instance(of: occurrence, parent: occurrence.parent.map { instances[$0] } ?? []))
        }
        for (index, occurrence) in occurrences.enumerated() {
            let item = structure.items[occurrence.item]
            try budget.reserveText(item.path, item.linkId, item.linkId) // Item state and retained response.
            for instance in instances[index] { try budget.reserveText(instance.path) }
            var conditions: [Components.Schemas.QuestionnaireScenarioConditionResult] = []
            for (condition, result) in zip(item.conditions, occurrence.conditions) {
                let evidence = result.answers.compactMap { answers[$0] }
                try budget.reserveText(condition.question, condition.operator)
                for instance in result.source.map({ instances[$0] }) ?? [] { try budget.reserveText(instance.path) }
                for answer in evidence { try budget.reserveAnswer(answer) }
                conditions.append(.init(
                    index: condition.index,
                    question: condition.question,
                    _operator: condition.operator,
                    outcome: result.outcome.map { $0 ? .met : .notMet } ?? .notEvaluated,
                    answers: evidence,
                    questionInstance: result.source.map { instances[$0] }
                ))
            }
            states.append(ItemState(
                path: item.path,
                linkId: item.linkId,
                instance: instances[index],
                state: occurrence.isEnabled.map { $0 ? .enabled : .disabled } ?? .notEvaluated,
                reason: Self.reason(occurrence.reason),
                conditions: conditions
            ))
        }
        for path in occurrences.filter({ $0.isEnabled == false }).flatMap(\.answers) {
            let diagnostic = ValidationDiagnostic.trove(
                "answer-excluded",
                path: path,
                message: "The item is disabled, so a completed response does not keep this answer.",
                severity: .information
            )
            try budget.reserveDiagnostic(diagnostic)
            diagnostics.append(diagnostic)
        }
    }

    /// The enclosing repeating groups and answers that tell the instance apart from others of its item.
    private func instance(of occurrence: Occurrence, parent: [Instance]) -> [Instance] {
        let item = structure.items[occurrence.item]
        var instance = parent
        if let answerIndex = occurrence.answerIndex, let parent = item.parent {
            instance.append(.init(path: structure.items[parent].path, index: answerIndex))
        }
        if item.isGroup, item.repeats {
            instance.append(.init(path: item.path, index: occurrence.repetition))
        }
        return instance
    }

    /// The answers a completed response keeps: everything except disabled items, in document order.
    func response() -> [Item] {
        var children: [Int?: [Int]] = [:]
        for (index, occurrence) in occurrences.enumerated() {
            children[occurrence.parent, default: []].append(index)
        }
        return response(children[nil] ?? [], children: children)
    }

    private func response(_ indices: [Int], children: [Int?: [Int]]) -> [Item] {
        indices.compactMap { index in
            let item = structure.items[occurrences[index].item]
            guard occurrences[index].isEnabled != false, let linkId = item.linkId else {
                return nil
            }
            let nested = children[index] ?? []
            if item.isGroup {
                let items = response(nested, children: children)
                return items.isEmpty ? nil : .init(linkId: linkId, item: items)
            }
            let kept = occurrences[index].answers.compactMap { answers[$0] }.enumerated().map { position, answer in
                var kept = answer
                let items = response(nested.filter { occurrences[$0].answerIndex == position }, children: children)
                kept.item = items.isEmpty ? nil : items
                return kept
            }
            return kept.isEmpty ? nil : .init(linkId: linkId, answer: kept)
        }
    }
}
