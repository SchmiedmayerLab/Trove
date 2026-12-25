//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import ModelsR4
import TroveAPITypes


extension QuestionnaireValidationService {
    private static let unitOptionExtension = "http://hl7.org/fhir/StructureDefinition/questionnaire-unitOption"
    private static let unitExtensions: Set<String> = ["http://hl7.org/fhir/StructureDefinition/questionnaire-unit", unitOptionExtension]

    /// The definitions whose answers the form records with another meaning, so that the server refuses or misreads them.
    static func checkRecordedAnswers(_ item: QuestionnaireItem, path: String) -> [ValidationDiagnostic] {
        checkInitialQuantities(item, path: path) + checkUnitOptions(item, path: path)
            + checkTimeOptions(item, path: path) + checkCharacters(item, path: path)
    }

    /// The form treats characters that are written differently in Unicode, such as `é` and `e` with an accent, as equal in some
    /// places and the pair rules do not. One normal form for everything that is compared leaves no such pair.
    private static func checkCharacters(_ item: QuestionnaireItem, path: String) -> [ValidationDiagnostic] {
        var compared = [("linkId", item.linkId.value?.string)]
        for (index, option) in (item.answerOption ?? []).enumerated() {
            switch option.value {
            case .coding(let coding): compared.append(("answerOption[\(index)]", coding.code?.value?.string))
            case .string(let text): compared.append(("answerOption[\(index)]", text.value?.string))
            default: break
            }
        }
        for (index, condition) in (item.enableWhen ?? []).enumerated() {
            compared.append(("enableWhen[\(index)].question", condition.question.value?.string))
            switch condition.answer {
            case .coding(let coding): compared.append(("enableWhen[\(index)].answerCoding", coding.code?.value?.string))
            case .string(let text): compared.append(("enableWhen[\(index)].answerString", text.value?.string))
            default: break
            }
        }
        return compared.compactMap { element, text in
            guard let text, !text.utf8.elementsEqual(text.precomposedStringWithCanonicalMapping.utf8) else {
                return nil
            }
            return .trove(
                "unicode-normal-form",
                path: "\(path).\(element)",
                message: "Identifiers, codes and compared texts need the Unicode normal form C.",
                nextAction: "Type the accented characters again, or convert the text to the normal form C."
            )
        }
    }

    /// The form records an initial quantity as a number in the question's one unit, without the comparator.
    private static func checkInitialQuantities(_ item: QuestionnaireItem, path: String) -> [ValidationDiagnostic] {
        let units = units(of: item)
        return (item.initial ?? []).enumerated().compactMap { index, initial in
            // Without a value it only states a unit.
            guard case .quantity(let quantity) = initial.value, quantity.value != nil else {
                return nil
            }
            let unit = units.first
            let isInUnit = units.count <= 1 && quantity.code?.value == unit?.code?.value && quantity.system?.value == unit?.system?.value
                // Without a coded unit, the form has no place for the text of the unit.
                && (unit != nil || quantity.unit == nil)
            guard quantity.comparator != nil || !isInUnit else {
                return nil
            }
            return .trove(
                "initial-quantity",
                path: "\(path).initial[\(index)]",
                message: "An initial quantity needs the question's only unit, with its code and system, and no comparator."
            )
        }
    }

    /// The units the question's answers can have.
    private static func units(of item: QuestionnaireItem) -> [Coding] {
        (item.extension ?? []).compactMap { element in
            guard unitExtensions.contains(element.url.value?.url.absoluteString ?? ""), case .coding(let unit) = element.value else {
                return nil
            }
            return unit
        }
    }

    /// The form records the code of a unit without its system if the option has none, and FHIR refuses such a quantity.
    /// It also tells the options apart by their code only.
    private static func checkUnitOptions(_ item: QuestionnaireItem, path: String) -> [ValidationDiagnostic] {
        var codes: Set<String> = []
        return (item.extension ?? []).enumerated().compactMap { index, element in
            guard element.url.value?.url.absoluteString == unitOptionExtension, case .coding(let unit) = element.value,
                  let code = unit.code?.value?.string else {
                return nil
            }
            guard codes.insert(code).inserted else {
                return .trove(
                    "unit-option-duplicate",
                    path: "\(path).extension[\(index)]",
                    message: "Two unit options have the code '\(code)', so the form cannot tell them apart.",
                    nextAction: "Keep one of the options."
                )
            }
            guard unit.system?.value == nil else {
                return nil
            }
            return .trove(
                "unit-option-system",
                path: "\(path).extension[\(index)]",
                message: "The unit '\(code)' needs its code system, or no answer in it can be submitted.",
                nextAction: "Add the system of the unit's code."
            )
        }
    }

    /// The form does not keep every digit of a fraction, so the answer could differ from the option.
    private static func checkTimeOptions(_ item: QuestionnaireItem, path: String) -> [ValidationDiagnostic] {
        (item.answerOption ?? []).enumerated().compactMap { index, option in
            guard case .time(let time) = option.value, time.value?.description.contains(".") == true else {
                return nil
            }
            return .trove("time-option-fraction", path: "\(path).answerOption[\(index)]", message: "A time option needs whole seconds.")
        }
    }

    /// The questions beneath a choice with several selections.
    ///
    /// The form asks such a question once and records its answer beneath the first selected option only. The response then
    /// assigns the answer to that option, and lacks it beneath the others if the question is required.
    static func checkFollowUps(_ children: [QuestionnaireItem], path: String, isBeneathRepeating: Bool = false) -> [ValidationDiagnostic] {
        children.enumerated().flatMap { index, item in
            let path = "\(path).item[\(index)]"
            let isQuestion = item.type.value != .group && item.type.value != .display
            let nested = checkFollowUps(
                item.item ?? [], path: path, isBeneathRepeating: isBeneathRepeating || (isQuestion && item.repeats?.value?.bool == true)
            )
            guard isBeneathRepeating, isQuestion else {
                return nested
            }
            let finding = ValidationDiagnostic.trove(
                "repeated-follow-up",
                path: path,
                message: "Question '\(item.linkId.value?.string ?? "")' belongs to each selected option, but is asked only once.",
                nextAction: "Place the question after the choice and show it with enableWhen, or allow only one selection."
            )
            return [finding] + nested
        }
    }

    /// The conditions that some answers leave undecided, for which the server refuses a completed response.
    ///
    /// A quantity only has an order with a quantity in the same coded unit, and a day only compares with a day.
    static func checkUndecidedConditions(_ children: [QuestionnaireItem]) -> [ValidationDiagnostic] {
        var items: [(item: QuestionnaireItem, path: String)] = []
        var pending = children.enumerated().map { (item: $1, path: "Questionnaire.item[\($0)]") }
        while let entry = pending.popLast() {
            items.append(entry)
            pending += (entry.item.item ?? []).enumerated().map { ($1, "\(entry.path).item[\($0)]") }
        }
        // Grove reports a condition whose question is unknown or ambiguous.
        let questions = Dictionary(grouping: items.map(\.item)) { $0.linkId.value?.string ?? "" }.compactMapValues { $0.count == 1 ? $0.first : nil }
        return items.flatMap { entry in
            (entry.item.enableWhen ?? []).enumerated().compactMap { index, condition in
                guard let question = questions[condition.question.value?.string ?? ""] else {
                    return nil
                }
                return checkUnit(of: condition, on: question, in: entry, at: index)
                    ?? checkPrecision(of: condition, on: question, in: entry, at: index)
            }
        }
    }

    private static func checkUnit(
        of condition: QuestionnaireItemEnableWhen, on question: QuestionnaireItem, in entry: (item: QuestionnaireItem, path: String), at index: Int
    ) -> ValidationDiagnostic? {
        guard question.type.value == .quantity,
              [.greaterThan, .lessThan, .greaterThanOrEqual, .lessThanOrEqual].contains(condition.operator.value),
              case .quantity(let threshold) = condition.answer, isComparable(threshold),
              !hasOrder(threshold, withAnswersIn: units(of: question)) else {
            return nil
        }
        return .trove(
            "enable-when-unit",
            path: "\(entry.path).enableWhen[\(index)].answerQuantity",
            message: "Item '\(entry.item.linkId.value?.string ?? "")': an answer to question '\(question.linkId.value?.string ?? "")' "
                + "has an order only with a quantity in the same coded unit.",
            nextAction: "Give the question one unit, and state that unit's system and code in the condition."
        )
    }

    /// The form records a full date and whole seconds, or the question's initial value as stated. Without the day, or with a
    /// fraction, a value can overlap the one it is compared with.
    private static func checkPrecision(
        of condition: QuestionnaireItemEnableWhen, on question: QuestionnaireItem, in entry: (item: QuestionnaireItem, path: String), at index: Int
    ) -> ValidationDiagnostic? {
        let isPrecise = switch (question.type.value, condition.answer) {
        case (.date, .date(let date)): hasPrecision(date.value)
        case (.dateTime, .dateTime(let dateTime)): hasPrecision(dateTime.value?.date) && hasPrecision(dateTime.value?.time)
        case (.time, .time(let time)): hasPrecision(time.value)
        default: true
        }
        let isTemporal = switch condition.answer {
        case .date, .dateTime, .time: true
        default: false
        }
        guard !isPrecise || (isTemporal && !hasPreciseInitial(question)) else {
            return nil
        }
        return .trove(
            "enable-when-precision",
            path: "\(entry.path).enableWhen[\(index)]",
            message: "Item '\(entry.item.linkId.value?.string ?? "")': the condition on question '\(question.linkId.value?.string ?? "")' "
                + "needs full dates and whole seconds, also in the question's initial value.",
            nextAction: "State the day in the condition and in the initial value, and leave out the fraction of a second."
        )
    }

    private static func hasPreciseInitial(_ question: QuestionnaireItem) -> Bool {
        (question.initial ?? []).allSatisfy { initial in
            switch initial.value {
            case .date(let date): hasPrecision(date.value)
            case .dateTime(let dateTime): hasPrecision(dateTime.value?.date) && hasPrecision(dateTime.value?.time)
            case .time(let time): hasPrecision(time.value)
            default: true
            }
        }
    }

    private static func hasPrecision(_ date: FHIRDate?) -> Bool {
        date.map { $0.day != nil } ?? true
    }

    private static func hasPrecision(_ time: FHIRTime?) -> Bool {
        time?.description.contains(".") != true
    }

    /// Whether the condition states a quantity Grove accepts. It reports every other one itself.
    private static func isComparable(_ threshold: Quantity) -> Bool {
        threshold.value?.value != nil && threshold.comparator == nil && (threshold.code == nil || threshold.system != nil)
    }

    /// Whether every answer in one of `units` is in the coded unit of `threshold`.
    private static func hasOrder(_ threshold: Quantity, withAnswersIn units: [Coding]) -> Bool {
        guard let code = threshold.code?.value?.string, let system = threshold.system?.value?.url.absoluteString, !units.isEmpty else {
            return false
        }
        // Grove compares both by their characters as written, without Unicode normalization.
        return units.allSatisfy { unit in
            unit.code?.value?.string.utf8.elementsEqual(code.utf8) == true
                && unit.system?.value?.url.absoluteString.utf8.elementsEqual(system.utf8) == true
        }
    }
}
