//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import GroveQuestionnaireFHIR
import ModelsR4
import Testing
import TroveAPITypes
@testable import TroveServer


/// A participant can submit every questionnaire that publication accepts: the server accepts the response Grove's form exports.
struct PublishedQuestionnaireAnswerTests {
    /// The items of the questionnaires in the fixtures and the admission tests, each as a JSON list.
    private static func fixtures() throws -> [(name: String, items: String)] {
        func json(_ value: Any?) throws -> String {
            String(decoding: try JSONSerialization.data(withJSONObject: #require(value), options: [.sortedKeys]), as: UTF8.self)
        }
        func object(at url: URL) throws -> [String: Any] {
            try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        }
        let directory = QuestionnaireScenarioFixture.directory
        let scenarios = try QuestionnaireScenarioFixture.all().map { fixture in
            let questionnaire = try object(at: directory.appending(path: fixture.file))["questionnaire"] as? [String: Any]
            return (fixture.file, try json(questionnaire?["item"]))
        }
        let conditionCases = try object(at: directory.appending(path: "../refused-conditions.json"))["refusedConditionCases"]
        let conditions = try #require(conditionCases as? [[String: Any]])
        return try scenarios + conditions.map { ($0["id"] as? String ?? "", try json($0["items"])) }
            + ChoiceOptionAdmissionTests.definitions.map { ($0.items, "[\($0.items)]") }
    }

    private static func flattened(_ items: [QuestionnaireItem]) -> [QuestionnaireItem] {
        items.flatMap { [$0] + flattened($0.item ?? []) }
    }

    /// A common number, and those at and next to the values of `conditions`.
    private static func numbers(comparedIn conditions: [QuestionnaireItemEnableWhen]) -> [Double] {
        let stated = conditions.compactMap { condition -> Double? in
            switch condition.answer {
            case .integer(let value): value.value.map { Double($0.integer) }
            case .decimal(let value): value.value.flatMap { Double("\($0.decimal)") }
            case .quantity(let value): value.value?.value.flatMap { Double("\($0.decimal)") }
            default: nil
            }
        }
        return [5] + stated.flatMap { [$0 - 1, $0, $0 + 1] }
    }

    /// The identifiers Grove's form gives the options of `item`.
    private static func options(of item: QuestionnaireItem) -> [String] {
        (item.answerOption ?? []).compactMap { option in
            switch option.value {
            case .coding(let coding):
                [coding.system?.value?.url.absoluteString, coding.code?.value?.string].compactMap(\.self).joined(separator: "|")
            case .date(let date): date.value.map { "date|\($0.description)" }
            case .integer(let integer): integer.value.map { "integer|\($0.integer)" }
            case .string(let text): text.value.map { "string|\($0.string)" }
            case .time(let time): time.value.map { "time|\($0.description)" }
            case .reference: nil
            }
        }
    }

    /// Answers to `item` as a saved draft holds them: common ones, and those at and next to the values of `conditions`.
    private static func answers( // swiftlint:disable:this cyclomatic_complexity
        to item: QuestionnaireItem, conditions: [QuestionnaireItemEnableWhen]
    ) throws -> [[String: Any]] {
        let numbers = numbers(comparedIn: conditions)
        func dates(_ components: [DateComponents]) throws -> [[String: Any]] {
            try components.map { ["date": ["_0": try JSONSerialization.jsonObject(with: JSONEncoder().encode($0))]] }
        }
        func strings(_ values: [String]) -> [[String: Any]] {
            values.map { ["string": ["_0": $0]] }
        }
        switch item.type.value {
        case .boolean:
            return [true, false].map { ["bool": ["_0": $0]] }
        case .integer:
            return numbers.filter { $0 == $0.rounded() }.map { ["number": ["_0": $0]] }
        case .decimal:
            return numbers.map { ["number": ["_0": $0]] }
        case .quantity:
            let units = (item.extension ?? []).compactMap { element -> String? in
                if case .coding(let unit) = element.value { unit.code?.value?.string } else { nil }
            }
            return numbers.flatMap { number -> [[String: Any]] in
                units.count > 1 ? units.map { ["quantity": ["_0": number, "unitCode": $0]] } : [["number": ["_0": number]]]
            }
        case .string, .text:
            return strings(["Synthetic"] + conditions.compactMap { if case .string(let text) = $0.answer { text.value?.string } else { nil } })
        case .url:
            return strings(["https://example.org"])
        case .date:
            let compared = conditions.compactMap { condition -> DateComponents? in
                guard case .date(let date) = condition.answer, let day = date.value, let month = day.month, let number = day.day else {
                    return nil
                }
                return .init(year: day.year, month: Int(month), day: Int(number))
            }
            return try dates(compared + [
                .init(year: 2026, month: 6, day: 1), .init(year: 1999, month: 12, day: 31), .init(year: 2026, month: 1, day: 2)
            ])
        case .dateTime:
            return try dates([
                .init(year: 2026, month: 6, day: 1, hour: 9, minute: 0), .init(year: 1999, month: 12, day: 31, hour: 23, minute: 59)
            ])
        case .time:
            return try dates([.init(hour: 9, minute: 0), .init(hour: 23, minute: 59), .init(hour: 0, minute: 0)])
        case .choice, .openChoice:
            let options = options(of: item)
            let selections = options.map { [$0] } + (item.repeats?.value?.bool == true ? [options] : [])
            let own: [[String: Any]] = item.type.value == .openChoice
                ? [["choice": ["selectedOptions": [String](), "freeTextOtherResponse": "Other"] as [String: Any]]] : []
            return selections.map { ["choice": ["selectedOptions": $0]] } + own
        default:
            return []
        }
    }

    /// The response to `entries` without the answers of disabled questions, which the form removes in the same order before its export.
    ///
    /// The form's own rules are not public. Grove's tests compare them with the rules used here.
    private static func response(
        to bytes: Data, linkIds: [String], entries: [String: Any], enablement: QuestionnaireEnablement
    ) throws -> Data {
        var entries = entries
        while true {
            let response = try ChoiceOptionAdmissionTests.response(to: bytes, entries: entries)
            let resource = try #require(JSONSerialization.jsonObject(with: response) as? [String: Any])
            let evaluation = try enablement.evaluate(answers: JSONSerialization.data(withJSONObject: resource["item"] ?? [Any]()))
            // The answer of a question whose enablement is unknown stays, so the server has to refuse it.
            let possible = Set(evaluation.occurrences.filter { $0.isEnabled != false }.map { enablement.items[$0.item].linkId })
            guard let disabled = linkIds.first(where: { entries[$0] != nil && !possible.contains($0) }) else {
                return response
            }
            entries[disabled] = nil
        }
    }

    @Test
    func exportedResponsesToPublishedQuestionnairesAreAccepted() async throws {
        let service = QuestionnaireValidationService(validator: QuestionnaireWorkerReply.validator())
        let language = try #require(LanguageTag(rawValue: "en-US"))
        var accepted = 0
        for (name, items) in try Self.fixtures() {
            let bytes = ChoiceOptionAdmissionTests.questionnaire(withItems: items)
            guard try await service.validate(bytes: bytes, evaluationInstant: ChoiceOptionAdmissionTests.instant).status == .valid else {
                continue
            }
            accepted += 1
            let questions = Self.flattened(try JSONDecoder().decode(ModelsR4.Questionnaire.self, from: bytes).item ?? [])
            let conditions = questions.flatMap { $0.enableWhen ?? [] }
            let answers = try questions.compactMap { question -> (linkId: String, answers: [[String: Any]])? in
                let linkId = try #require(question.linkId.value?.string)
                let answers = try Self.answers(to: question, conditions: conditions.filter { $0.question.value?.string == linkId })
                // An optional question can also stay unanswered.
                let unanswered: [[String: Any]] = question.required?.value?.bool == true ? [] : [[:]]
                return answers.isEmpty ? nil : (linkId, answers + unanswered)
            }
            let enablement = try QuestionnaireEnablement(questionnaire: bytes)
            // Every answer of every question once, with the other questions at different answers.
            for round in 0..<(answers.map(\.answers.count).max() ?? 0) {
                for offset in 0...1 {
                    let entries = Dictionary(uniqueKeysWithValues: answers.enumerated().compactMap { index, question -> (String, Any)? in
                        let value = question.answers[(round + index * offset) % question.answers.count]
                        return value.isEmpty ? nil : (question.linkId, ["value": value, "nestedResponses": [String: Any]()] as [String: Any])
                    })
                    let response = try Self.response(to: bytes, linkIds: answers.map(\.linkId), entries: entries, enablement: enablement)
                    let admission = QuestionnaireResponseValidationService.validateCompletion(
                        questionnaire: bytes, response: response, language: language
                    )
                    #expect(admission.status == .valid, "\(name) \(entries): \(admission.diagnostics)")
                }
            }
        }
        // Most admission definitions and conditions of the guide are refused on purpose.
        #expect(accepted >= 20)
    }
}
