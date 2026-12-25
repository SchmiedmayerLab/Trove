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
import TroveAPIServer


/// The items of one Questionnaire with their conditions, as Grove reads them, and Trove's findings for them.
///
/// Grove decides which conditions can be evaluated, which items depend on themselves and which conditions may not decide
/// as their author intends. Trove bounds the size of what it evaluates and words the findings.
struct QuestionnaireStructure {
    struct Item {
        let path: String
        let linkId: String?
        let type: String?
        let text: String?
        let repeats: Bool
        let required: Bool
        let enableBehavior: String?
        let parent: Int?
        var children: [Int] = []
        var conditions: [Condition] = []

        var isGroup: Bool {
            type == "group"
        }
    }

    struct Condition {
        let index: Int
        let question: String?
        let `operator`: String?
        let answer: Components.Schemas.QuestionnaireScenarioAnswer?
        /// The item the condition names.
        let target: Int?
    }

    enum BoundExceeded: Error {
        case items
        case depth
        case conditions
    }

    static let maximumItems = 512
    /// Grove reads no questionnaire that nests its items deeper.
    static let maximumDepth = GroveQuestionnaire.Questionnaire.maximumItemNesting
    static let maximumDiagnostics = 200
    /// The FHIR R4 `Questionnaire.item.type` codes.
    private static let itemTypes: Set<String> = [
        "group", "display", "boolean", "decimal", "integer", "date", "dateTime", "time", "string", "text", "url", "choice",
        "open-choice", "attachment", "reference", "quantity"
    ]

    var items: [Item] = []
    /// The conditions as Grove evaluates them, with the same item positions as ``items``; `nil` when the resource cannot be read.
    private(set) var enablement: QuestionnaireEnablement?
    private(set) var diagnostics: [ValidationDiagnostic] = []
    /// The findings for conditions and dependency cycles that leave an item's enablement undecided, whatever the answers are.
    var enablementFindings: [ValidationDiagnostic] = []
    /// The warnings for option and condition codings without a system.
    var codingFindings: [ValidationDiagnostic] = []

    init(bytes: Data) throws(BoundExceeded) {
        guard let enablement = try? QuestionnaireEnablement(questionnaire: bytes) else {
            diagnostics = [Self.unreadable]
            enablementFindings = diagnostics
            return
        }
        var depths: [Int] = []
        for item in enablement.items {
            depths.append(1 + (item.parent.map { depths[$0] } ?? 0))
        }
        guard depths.allSatisfy({ $0 <= Self.maximumDepth }) else {
            throw .depth
        }
        guard enablement.items.count <= Self.maximumItems else {
            throw .items
        }
        guard enablement.items.reduce(0, { $0 + $1.conditions.count }) <= ScenarioReportBudget.maximumConditions else {
            throw .conditions
        }
        self.enablement = enablement
        // Structure problems and expressions first, then the findings of each item in document order, then the dependency cycles.
        var found = enablement.structureProblems.map(Self.finding) + enablement.expressions.map(Self.finding)
        for (index, item) in enablement.items.enumerated() {
            items.append(Item(
                path: item.path,
                linkId: item.linkId,
                type: item.type,
                text: item.text,
                repeats: item.repeats,
                required: item.required,
                enableBehavior: item.enableBehavior,
                parent: item.parent
            ))
            if let parent = item.parent {
                items[parent].children.append(index)
            }
            found += identityFindings(of: index, in: enablement)
            let known = (enablement: enablementFindings.count, coding: codingFindings.count)
            readConditions(of: index, in: enablement, warnings: &found)
            found += enablementFindings[known.enablement...] + codingFindings[known.coding...]
        }
        let cycles = cycleFindings(enablement.cycles)
        enablementFindings += cycles
        found += cycles
        diagnostics = ValidationDiagnostic.ordered(found, limit: Self.maximumDiagnostics)
    }

    /// The findings about one item's identity and type.
    private func identityFindings(of index: Int, in enablement: QuestionnaireEnablement) -> [ValidationDiagnostic] {
        let item = enablement.items[index]
        var found: [ValidationDiagnostic] = []
        if let linkId = item.linkId {
            if enablement.items[..<index].contains(where: { $0.linkId == linkId }) {
                found.append(.trove("link-id-unique", path: "\(item.path).linkId", message: "Another item already uses linkId '\(linkId)'."))
            }
        } else {
            found.append(.trove("link-id-missing", path: "\(item.path).linkId", message: "The item has no linkId."))
        }
        if !(item.type.map(Self.itemTypes.contains) ?? false) {
            found.append(.trove("item-type", path: "\(item.path).type", message: "The item has no FHIR R4 Questionnaire item type."))
        }
        return found
    }
}


extension QuestionnaireStructure {
    private static var unreadable: ValidationDiagnostic {
        .trove("fhir-structure", path: "Questionnaire", message: "The resource cannot be read as a Questionnaire.")
    }

    /// A coding without a system equals only another coding without one, which conditions rarely intend.
    static func missingSystem(at path: String) -> ValidationDiagnostic {
        .trove(
            "coding-system",
            path: path,
            message: "The coding has no system, so it matches only a coding that has no system either.",
            severity: .warning,
            nextAction: "Add the code system's URL."
        )
    }

    private static func finding(_ problem: QuestionnaireEnablement.StructureProblem) -> ValidationDiagnostic {
        switch problem.kind {
        case .itemsNotList: .trove("item-structure", path: problem.path, message: "Items must be a JSON array.")
        case .itemNotObject: .trove("item-structure", path: problem.path, message: "An item must be a JSON object.")
        }
    }

    /// An expression, which is not evaluated.
    private static func finding(_ expression: QuestionnaireEnablement.Expression) -> ValidationDiagnostic {
        .trove(
            "expression-not-evaluated",
            path: expression.path,
            message: "The expression in '\(expression.url ?? "an extension")' is not evaluated, so branches that depend on it are not verified.",
            severity: .warning
        )
    }
}
