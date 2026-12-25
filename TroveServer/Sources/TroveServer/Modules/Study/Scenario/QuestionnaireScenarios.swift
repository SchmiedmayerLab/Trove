//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import TroveAPIServer


/// Derives a Questionnaire's branching graph and evaluates named synthetic answer sets against it, without side effects.
enum QuestionnaireScenarios {
    enum BoundExceeded: Error, Equatable {
        /// The Questionnaire has more items, conditions or nesting levels than the evaluator reads.
        case questionnaire
        /// A scenario's answers produce more item instances than the evaluator reads.
        case scenario(String)
        /// The aggregate report would exceed a request-wide limit.
        case report
    }

    /// The identity of the evaluation rules, which includes those of the pinned Grove release. The shared scenario fixtures name the identity they were written for.
    static let evaluator = "trove-questionnaire-scenarios-3"
    static let maximumInstances = 5_000

    static func evaluate(
        _ bytes: Data, scenarios: [Components.Schemas.QuestionnaireScenario]
    ) throws(BoundExceeded) -> (graph: Components.Schemas.QuestionnaireGraph, results: [Components.Schemas.QuestionnaireScenarioResult]) {
        guard scenarios.count <= ScenarioReportBudget.maximumScenarios else { throw .report }
        let structure: QuestionnaireStructure
        do {
            structure = try QuestionnaireStructure(bytes: bytes)
        } catch {
            throw .questionnaire
        }
        var budget = ScenarioReportBudget()
        try budget.reserveGraph(structure)
        var results: [Components.Schemas.QuestionnaireScenarioResult] = []
        for scenario in scenarios {
            results.append(try evaluate(scenario, in: structure, budget: &budget))
        }
        return (graph(of: structure), results)
    }

    static func graph(of structure: QuestionnaireStructure) -> Components.Schemas.QuestionnaireGraph {
        let items = structure.items
        let nodes = items.map { item in
            Components.Schemas.QuestionnaireGraphNode(
                path: item.path,
                linkId: item.linkId,
                _type: item.type,
                parent: item.parent.map { items[$0].path },
                text: item.text,
                enableBehavior: item.enableBehavior,
                repeats: item.repeats,
                required: item.required
            )
        }
        var edges: [Components.Schemas.QuestionnaireGraphEdge] = []
        let siblingGroups = [items.indices.filter { items[$0].parent == nil }] + items.map(\.children)
        for item in items {
            for child in item.children {
                edges.append(.init(kind: .containment, from: item.path, to: items[child].path))
            }
        }
        for siblings in siblingGroups {
            for (previous, next) in zip(siblings, siblings.dropFirst()) {
                edges.append(.init(kind: .order, from: items[previous].path, to: items[next].path))
            }
        }
        for item in items {
            for condition in item.conditions {
                guard let target = condition.target else {
                    continue
                }
                edges.append(.init(kind: .dependency, from: items[target].path, to: item.path, condition: .init(
                    index: condition.index, question: condition.question ?? "", _operator: condition.operator, answer: condition.answer
                )))
            }
        }
        return .init(
            complete: structure.diagnostics.allSatisfy { $0.severity == .information },
            nodes: nodes,
            edges: edges,
            diagnostics: structure.diagnostics
        )
    }

    private static func evaluate(
        _ scenario: Components.Schemas.QuestionnaireScenario, in structure: QuestionnaireStructure, budget: inout ScenarioReportBudget
    ) throws(BoundExceeded) -> Components.Schemas.QuestionnaireScenarioResult {
        try budget.reserveResponse(scenario)
        let states: ScenarioStates
        do {
            states = try ScenarioStates(
                scenario.item, structure: structure, limit: min(maximumInstances, budget.remainingOccurrences), budget: &budget
            )
        } catch is ScenarioStates.BoundExceeded {
            throw budget.remainingOccurrences < maximumInstances ? .report : .scenario(scenario.name)
        } catch let error as BoundExceeded {
            throw error
        } catch {
            // The answers were decoded from JSON, so Grove reads their encoding.
            throw .scenario(scenario.name)
        }
        let diagnostics = states.diagnostics
        let ordered = ValidationDiagnostic.ordered(diagnostics, limit: QuestionnaireStructure.maximumDiagnostics)
        return .init(
            name: scenario.name,
            complete: states.states.allSatisfy { $0.state != .notEvaluated } && ordered.allSatisfy { $0.severity != .error },
            items: states.states,
            response: states.response(),
            diagnostics: ordered
        )
    }
}
