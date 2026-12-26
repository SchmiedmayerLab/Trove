//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

@testable import TroveServer


extension ChoiceOptionAdmissionTests {
    /// Items of a questionnaire, and the rule and path of the finding that refuses them, if any.
    struct Definition: Sendable {
        let items: String
        var rule: String?
        var path: String?

        /// A quantity question with an initial quantity in `unit`, whose answers are in one of `units`.
        static func quantity(in unit: String, units: [String], isRefused: Bool, comparator: String = "") -> Self {
            let extensions = units.map { unit in
                #"{"url":"http://hl7.org/fhir/StructureDefinition/questionnaire-unitOption","valueCoding":{"system":"http://unitsofmeasure.org","code":"\#(unit)"}}"#
            }
            return Definition(
                items: #"""
                    {"linkId":"weight","text":"Weight","type":"quantity","extension":[\#(extensions.joined(separator: ","))],
                     "initial":[{"valueQuantity":{"value":2,\#(comparator)"system":"http://unitsofmeasure.org","code":"\#(unit)"}}]}
                    """#,
                rule: isRefused ? "initial-quantity" : nil,
                path: isRefused ? "Questionnaire.item[0].initial[0]" : nil
            )
        }

        /// A quantity question with one unit option for each of `units`, the JSON members of a coding.
        static func unitOptions(_ units: [String], refusedAt index: Int? = nil, rule: String = "unit-option-system") -> Self {
            let extensions = units.map {
                #"{"url":"http://hl7.org/fhir/StructureDefinition/questionnaire-unitOption","valueCoding":{\#($0)}}"#
            }
            return Definition(
                items: #"{"linkId":"water","text":"Water","type":"quantity","extension":[\#(extensions.joined(separator: ","))]}"#,
                rule: index.map { _ in rule },
                path: index.map { "Questionnaire.item[0].extension[\($0)]" }
            )
        }

        /// A quantity question answered in one of `units`, and a question that an ordered condition with `threshold` enables.
        static func ordered(
            above threshold: String, units: [String], isRefused: Bool, system: String = "http://unitsofmeasure.org"
        ) -> Self {
            let extensions = units.map { unit in
                #"""
                {"url":"http://hl7.org/fhir/StructureDefinition/questionnaire-unitOption",
                 "valueCoding":{"system":"\#(system)","code":"\#(unit)"}}
                """#
            }
            let members = extensions.isEmpty ? "" : #","extension":[\#(extensions.joined(separator: ","))]"#
            return Definition(
                items: #"""
                    {"linkId":"dose","text":"Dose","type":"quantity"\#(members)},
                    {"linkId":"more","text":"More","type":"string",
                     "enableWhen":[{"question":"dose","operator":">","answerQuantity":{"value":2,\#(threshold)}}]}
                    """#,
                rule: isRefused ? "enable-when-unit" : nil,
                path: isRefused ? "Questionnaire.item[1].enableWhen[0].answerQuantity" : nil
            )
        }

        /// A question of `type`, and one that a condition on it with `answer` enables.
        static func compared(_ type: String, with answer: String, isRefused: Bool, initial: String? = nil) -> Self {
            let members = initial.map { #","initial":[{"value\#($0)}]"# } ?? ""
            return Definition(
                items: """
                    {"linkId":"moment","text":"Moment","type":"\(type)"\(members)},
                    {"linkId":"more","text":"More","type":"string","enableWhen":[{"question":"moment","operator":">","answer\(answer)}]}
                    """,
                rule: isRefused ? "enable-when-precision" : nil,
                path: isRefused ? "Questionnaire.item[1].enableWhen[0]" : nil
            )
        }

        /// A question beneath `depth` - 1 groups.
        static func nested(_ depth: Int, isRefused: Bool) -> Self {
            let items = (1..<depth).reduce(into: #"{"linkId":"leaf","text":"Leaf","type":"string"}"#) { child, level in
                child = #"{"linkId":"group-\#(level)","text":"Group","type":"group","item":[\#(child)]}"#
            }
            return Definition(items: items, rule: isRefused ? "item-nesting" : nil, path: isRefused ? "Questionnaire" : nil)
        }

        /// A choice of drinks with a question about them, whose members `detail` states.
        static func followUp(repeats: Bool, detail: String, isRefused: Bool) -> Self {
            Definition(
                items: #"""
                    {"linkId":"drinks","text":"Drinks","type":"choice","repeats":\#(repeats),
                     "answerOption":[{"valueCoding":{"system":"urn:test","code":"coffee"}},{"valueCoding":{"system":"urn:test","code":"tea"}}],
                     "item":[{"linkId":"detail","text":"Detail",\#(detail)}]}
                    """#,
                rule: isRefused ? "repeated-follow-up" : nil,
                path: isRefused ? "Questionnaire.item[0].item[0]" : nil
            )
        }

        /// A choice with `options`, and a question that an ordered condition on it enables.
        static func ordered(_ type: String, _ options: String) -> Self {
            Definition(items: """
                {"linkId":"count","text":"Count","type":"\(type)","answerOption":[\(options)]},
                {"linkId":"more","text":"More","type":"string","enableWhen":[{"question":"count","operator":">","answerInteger":1}]}
                """)
        }
    }

    private static let milligrams = #""system":"http://unitsofmeasure.org","code":"mg""#
    static let definitions: [Definition] = [
        .quantity(in: "kg", units: ["kg"], isRefused: false),
        .quantity(in: "kg", units: ["kg"], isRefused: true, comparator: #""comparator":"<","#),
        .quantity(in: "g", units: ["kg"], isRefused: true),
        .quantity(in: "g", units: ["kg", "g"], isRefused: true),
        Definition(
            items: #"{"linkId":"dose","text":"Dose","type":"quantity","initial":[{"valueQuantity":{"value":2,"unit":"mg"}}]}"#,
            rule: "initial-quantity",
            path: "Questionnaire.item[0].initial[0]"
        ),
        .unitOptions([#""code":"cup""#], refusedAt: 0),
        .unitOptions(
            [#""system":"urn:a","code":"cup""#, #""system":"urn:b","code":"cup""#], refusedAt: 1, rule: "unit-option-duplicate"
        ),
        .unitOptions([#""system":"urn:test","code":"cup""#, #""code":"glass""#], refusedAt: 1),
        .unitOptions([#""system":"urn:test","code":"cup""#, #""system":"urn:test","code":"glass""#]),
        Definition(items: #"{"linkId":"water","text":"Water","type":"quantity"}"#),
        .nested(QuestionnaireStructure.maximumDepth, isRefused: false),
        .nested(QuestionnaireStructure.maximumDepth + 1, isRefused: true),
        .nested(31, isRefused: true),
        .followUp(repeats: true, detail: #""type":"string","required":true"#, isRefused: true),
        .followUp(repeats: true, detail: #""type":"string""#, isRefused: true),
        .followUp(repeats: true, detail: #""type":"display""#, isRefused: false),
        .followUp(repeats: false, detail: #""type":"string","required":true"#, isRefused: false),
        Definition(
            items: #"""
                {"linkId":"drinks","text":"Drinks","type":"choice","repeats":true,
                 "answerOption":[{"valueCoding":{"system":"urn:test","code":"coffee"}},{"valueCoding":{"system":"urn:test","code":"tea"}}],
                 "item":[{"linkId":"group","text":"Group","type":"group","item":[{"linkId":"cups","text":"Cups","type":"integer"}]}]}
                """#,
            rule: "repeated-follow-up",
            path: "Questionnaire.item[0].item[0].item[0]"
        ),
        .ordered("choice", #"{"valueInteger":1},{"valueInteger":2}"#),
        .ordered("choice", #"{"valueInteger":1},{"valueString":"Other"}"#),
        .ordered("open-choice", #"{"valueInteger":1}"#),
        .ordered(above: milligrams, units: ["mg"], isRefused: false),
        .ordered(above: milligrams, units: ["g"], isRefused: true),
        .ordered(above: milligrams, units: ["mg", "g"], isRefused: true),
        .ordered(above: milligrams, units: [], isRefused: true),
        .ordered(above: #""system":"urn:test","code":"caf\u00e9""#, units: [#"cafe\u0301"#], isRefused: true, system: "urn:test"),
        .ordered(above: #""unit":"tablets""#, units: [], isRefused: true),
        .ordered(above: #""system":"http://unitsofmeasure.org","unit":"g""#, units: ["mg"], isRefused: true),
        .compared("date", with: #"Date":"2026""#, isRefused: true),
        .compared("date", with: #"Date":"2026-06""#, isRefused: true),
        .compared("date", with: #"Date":"2026-06-01""#, isRefused: false),
        .compared("dateTime", with: #"DateTime":"2026-06""#, isRefused: true),
        .compared("dateTime", with: #"DateTime":"2026-06-01""#, isRefused: false),
        .compared("dateTime", with: #"DateTime":"2026-06-01T09:00:00Z""#, isRefused: false),
        .compared("dateTime", with: #"DateTime":"2026-06-01T09:00:00.5Z""#, isRefused: true),
        .compared("time", with: #"Time":"09:00:00""#, isRefused: false),
        .compared("time", with: #"Time":"09:00:00.250""#, isRefused: true),
        .compared("date", with: #"Date":"2026-06-01""#, isRefused: true, initial: #"Date":"2026-06""#),
        .compared("date", with: #"Date":"2026-06-01""#, isRefused: false, initial: #"Date":"2026-06-01""#),
        .compared("time", with: #"Time":"09:00:00""#, isRefused: true, initial: #"Time":"09:00:00.5""#),
        Definition(items: #"{"linkId":"caf\u00e9","text":"Place","type":"string"}"#),
        Definition(
            items: #"{"linkId":"cafe\u0301","text":"Place","type":"string"}"#,
            rule: "unicode-normal-form",
            path: "Questionnaire.item[0].linkId"
        ),
        Definition(
            items: #"{"linkId":"start","text":"Start","type":"choice","answerOption":[{"valueTime":"09:30:00.250"}]}"#,
            rule: "time-option-fraction",
            path: "Questionnaire.item[0].answerOption[0]"
        )
    ]
}
