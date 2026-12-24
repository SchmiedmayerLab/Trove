// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import GroveQuestionnaireFHIR
import ModelsR4


/// Supplements typed pair validation with the written scale that ModelsR4 loses when decoding a Decimal.
enum QuestionnaireDecimalScale {
    struct Check {
        var paths: Set<String> = []
        var findings: [ValidationDiagnostic] = []
    }

    private struct Item {
        let maximum: Int?
        let isGroup: Bool
        let children: [String: Self]

        init?(_ definition: ModelsR4.QuestionnaireItem) {
            let extensionValue = definition.extension?.first { $0.url.value?.url.absoluteString == extensionURL }?.value
            if case let .integer(primitive) = extensionValue, let integer = primitive.value?.integer {
                maximum = Int(integer)
            } else {
                maximum = nil
            }
            isGroup = definition.type.value == .group
            children = Self.index(definition.item ?? [])
            if maximum == nil && children.isEmpty {
                return nil
            }
        }

        static func index(_ definitions: [ModelsR4.QuestionnaireItem]) -> [String: Self] {
            var items: [String: Self] = [:]
            for definition in definitions {
                guard let id = definition.linkId.value?.string, let item = Self(definition) else {
                    continue
                }
                items[id] = item
            }
            return items
        }
    }

    static let extensionURL = "http://hl7.org/fhir/StructureDefinition/maxDecimalPlaces"
    static let rule = ValidationIssue.Code.answerDecimalPlaces.rawValue

    static func check(questionnaire: ModelsR4.Questionnaire, response: Data) throws -> Check {
        let items = Item.index(questionnaire.item ?? [])
        var result = Check()
        guard !items.isEmpty else {
            return result
        }
        let original = try StudyProjectionJSON.readResult(response)
        check(original["item"], against: items, at: "QuestionnaireResponse.item", result: &result)
        return result
    }

    private static func check(
        _ response: StudyProjectionJSON?,
        against definitions: [String: Item],
        at path: String,
        result: inout Check
    ) {
        guard !definitions.isEmpty, let items = response?.array else {
            return
        }
        for (index, item) in items.enumerated() {
            guard let id = item["linkId"]?.string, let definition = definitions[id] else {
                continue
            }
            let itemPath = "\(path)[\(index)]"
            if definition.isGroup {
                check(item["item"], against: definition.children, at: "\(itemPath).item", result: &result)
                continue
            }
            for (answerIndex, answer) in (item["answer"]?.array ?? []).enumerated() {
                let answerPath = "\(itemPath).answer[\(answerIndex)]"
                if let maximum = definition.maximum, case let .scalar(token) = answer["valueDecimal"],
                   let first = token.first, first == UInt8(ascii: "-") || (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(first) {
                    result.paths.insert(answerPath)
                    if exceeds(maximum, token: token) {
                        result.findings.append(.trove(rule, path: answerPath, message: "Answer exceeds maxDecimalPlaces."))
                    }
                }
                check(answer["item"], against: definition.children, at: "\(answerPath).item", result: &result)
            }
        }
    }

    /// JSON numeric scale is the fraction length minus the exponent, clamped to zero.
    private static func exceeds(_ maximum: Int, token: Data) -> Bool {
        if maximum < 0 {
            return true
        }
        let parts = String(decoding: token, as: UTF8.self).split(maxSplits: 1) { $0 == "e" || $0 == "E" }
        let fractionalDigits = parts[0].split(separator: ".", maxSplits: 1).dropFirst().first?.count ?? 0
        guard parts.count > 1 else {
            return fractionalDigits > maximum
        }
        // Compare without subtracting a possibly unbounded exponent.
        let spelling = parts[1]
        let negative = spelling.first == "-"
        let magnitude = spelling.drop(while: { $0 == "+" || $0 == "-" || $0 == "0" })
        guard !magnitude.isEmpty else {
            return fractionalDigits > maximum
        }
        guard let exponent = Int(magnitude) else {
            return negative
        }
        return (negative ? -exponent : exponent) < fractionalDigits - maximum
    }
}
