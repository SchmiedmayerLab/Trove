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


extension QuestionnaireStructure {
    private static func apiAnswer(kind: String, json: ScenarioJSON) -> Components.Schemas.QuestionnaireScenarioAnswer? {
        let members: [String: Set<String>] = [
            "Coding": ["system", "version", "code", "display"], "Quantity": ["value", "comparator", "unit", "system", "code"],
            "Reference": ["reference", "display"], "Attachment": ["contentType", "url", "title"]
        ]
        let value = members[kind].map { allowed in ScenarioJSON.object((json.object ?? [:]).filter { allowed.contains($0.key) }) } ?? json
        return ScenarioJSON.object(["value\(kind)": value]).converted(to: Components.Schemas.QuestionnaireScenarioAnswer.self)
    }

    private static func finding(_ problem: QuestionnaireEnablement.Item.Problem, path: String) -> ValidationDiagnostic {
        switch problem {
        case .conditionsUnreadable:
            .trove("enable-when-value", path: "\(path).enableWhen", message: "enableWhen must be an array of conditions.")
        case .behaviorUnknown:
            .trove("enable-behavior-value", path: "\(path).enableBehavior", message: "enableBehavior must be all or any.")
        case .behaviorMissing:
            .trove(
                "enable-behavior-required",
                path: "\(path).enableBehavior",
                message: "An item with several conditions must state enableBehavior.",
                nextAction: "Set enableBehavior to all or any."
            )
        case .conditionsAndExpression:
            .trove(
                "enable-when-expression-conflict",
                path: path,
                message: "An item uses either enableWhen or an enableWhenExpression, not both."
            )
        }
    }

    private static func finding(_ warning: QuestionnaireEnablement.Condition.Warning, path: String) -> ValidationDiagnostic {
        switch warning {
        case .codingWithoutSystem:
            missingSystem(at: "\(path).answerCoding")
        case .questionRepeatsOutsideContext:
            .trove(
                "repeat-context",
                path: "\(path).question",
                message: "The question repeats outside the gated item's repeat context, so document order decides: the nearest "
                    + "preceding occurrence, otherwise the nearest following one.",
                severity: .warning
            )
        case .questionFollowsInRepeatContext:
            .trove(
                "repeat-context",
                path: "\(path).question",
                message: "The question follows the gated item inside a repeating context, so every instance after the first "
                    + "reads the preceding instance's occurrence of the question.",
                severity: .warning
            )
        }
    }

    /// The finding for a condition that no answer can decide.
    private static func finding(
        _ problem: QuestionnaireEnablement.Condition.Problem, path: String, question: String?, answer: String
    ) -> ValidationDiagnostic {
        switch problem {
        case .questionUnknown:
            .trove("enable-when-question", path: "\(path).question", message: question.map {
                "The condition names linkId '\($0)', which no item uses."
            } ?? "The condition names no question.")
        case .questionAmbiguous:
            .trove(
                "enable-when-question",
                path: "\(path).question",
                message: "The condition names linkId '\(question ?? "")', which several items use."
            )
        case .questionNotAnswerable:
            .trove("enable-when-not-answerable", path: "\(path).question", message: "The condition names an item without answers it can compare.")
        case .operatorUnknown:
            .trove("enable-when-operator", path: "\(path).operator", message: "The condition needs a FHIR R4 enableWhen operator.")
        case .answerUnreadable:
            .trove("enable-when-answer", path: path, message: "The condition needs exactly one valid answer value of a FHIR R4 answer type.")
        case .answerIncomplete:
            .trove("enable-when-answer", path: "\(path).\(answer)", message: "The answer has no code or value to compare.")
        case .answerUnitWithoutSystem:
            .trove(
                "enable-when-answer",
                path: "\(path).\(answer)",
                message: "The quantity has a unit code without a system.",
                nextAction: "Add the system of the unit code, for example http://unitsofmeasure.org."
            )
        case .answerWithComparator:
            .trove("enable-when-answer", path: "\(path).\(answer)", message: "The quantity has a comparator, so it compares with no answer.")
        case .answerTypeMismatch:
            .trove("enable-when-type", path: path, message: "The answers of the question cannot be compared with \(answer).")
        case .answerUnordered:
            .trove("enable-when-operator-type", path: "\(path).operator", message: "\(answer) values have no order.")
        }
    }

    /// Reads one item's conditions and records why Grove cannot evaluate them, and where they may not decide as intended.
    mutating func readConditions(of index: Int, in enablement: QuestionnaireEnablement, warnings: inout [ValidationDiagnostic]) {
        let item = enablement.items[index]
        codingFindings += item.warnings.map { warning in
            switch warning {
            case .optionCodingWithoutSystem(let option): Self.missingSystem(at: "\(item.path).answerOption[\(option)].valueCoding")
            }
        }
        var errors = item.problems.map { Self.finding($0, path: item.path) }
        for (position, condition) in item.conditions.enumerated() {
            let path = "\(item.path).enableWhen[\(position)]"
            let answer = condition.answer.flatMap { answer in
                (try? JSONDecoder().decode(ScenarioJSON.self, from: answer.json)).flatMap {
                    Self.apiAnswer(kind: String(answer.name.dropFirst("answer".count)), json: $0)
                }
            }
            items[index].conditions.append(Condition(
                index: position, question: condition.linkId, operator: condition.operator, answer: answer, target: condition.question
            ))
            errors += condition.problems.map {
                Self.finding($0, path: path, question: condition.linkId, answer: condition.answer?.name ?? "answer")
            }
            for warning in condition.warnings {
                if warning == .codingWithoutSystem {
                    codingFindings.append(Self.missingSystem(at: "\(path).answerCoding"))
                } else {
                    warnings.append(Self.finding(warning, path: path))
                }
            }
        }
        enablementFindings += errors.map { error in
            var named = error
            named.message = "Item '\(item.linkId ?? "")': \(error.message)"
            return named
        }
    }

    /// Each cycle once, at its first item.
    func cycleFindings(_ cycles: [[Int]]) -> [ValidationDiagnostic] {
        cycles.map { members in
            let names = members.map { "'\(items[$0].linkId ?? items[$0].path)'" }.joined(separator: ", ")
            return .trove(
                "dependency-cycle",
                path: items[members[0]].path,
                message: "Items \(names) depend on their own state through their conditions or enclosing items."
            )
        }
    }
}
