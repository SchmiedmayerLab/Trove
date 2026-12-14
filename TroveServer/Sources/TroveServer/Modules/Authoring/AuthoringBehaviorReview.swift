// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import TroveAPIServer


enum AuthoringBehaviorReview {
    private struct Response: Decodable {
        let item: [Components.Schemas.QuestionnaireScenarioItem]? // swiftlint:disable:this discouraged_optional_collection
    }

    static func evaluate(_ scenarios: [Components.Schemas.AuthoringScenario], questionnaire: Data) throws -> [Bool] {
        let inputs = try scenarios.map { scenario in
            guard (1...512).contains(scenario.expected.count),
                  let response = try? JSONDecoder().decode(Response.self, from: Data(scenario.response.utf8)) else {
                throw ServerError.badRequest("Each scenario requires a response and bounded expected item states")
            }
            return Components.Schemas.QuestionnaireScenario(name: scenario.name, item: response.item ?? [])
        }
        try Components.Schemas.QuestionnaireScenarioInput(scenarios: inputs).validateBounds()
        let evaluation: (graph: Components.Schemas.QuestionnaireGraph, results: [Components.Schemas.QuestionnaireScenarioResult])
        do {
            evaluation = try QuestionnaireScenarios.evaluate(questionnaire, scenarios: inputs)
        } catch {
            throw ServerError.badRequest("Candidate or scenarios exceed evaluation limits")
        }
        return zip(scenarios, evaluation.results).map { scenario, result in
            evaluation.graph.complete && result.complete && scenario.expected.count == result.items.count
                && zip(scenario.expected, result.items).allSatisfy { expected, actual in
                    expected.path == actual.path && expected.instance == actual.instance && expected.state.rawValue == actual.state.rawValue
                }
        }
    }
}
