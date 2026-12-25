//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation


/// A standard translation, whose `lang` and `content` parts carry no extensions of their own.
private struct Translation: Decodable {
    private struct Part: Decodable {
        init(from decoder: any Decoder) throws {
            let url = try decoder.container(keyedBy: QuestionnaireExtensionBoundary.Member.self)
                .decodeIfPresent(String.self, forKey: .url)
            guard url == "lang" || url == "content" else {
                try QuestionnaireExtensionBoundary.report(.translationPart, at: decoder.codingPath, in: decoder)
                return
            }
            try QuestionnaireExtensionBoundary.check(decoder) { _ in nil }
        }
    }

    init(from decoder: any Decoder) throws {
        let url = try decoder.container(keyedBy: QuestionnaireExtensionBoundary.Member.self)
            .decodeIfPresent(String.self, forKey: .url)
        guard url == QuestionnaireLanguages.translationURL else {
            try QuestionnaireExtensionBoundary.report(.translationOnly, at: decoder.codingPath, in: decoder)
            return
        }
        try QuestionnaireExtensionBoundary.check(decoder) { _ in [Part].self }
    }
}


/// Item declarations the pinned Grove converter reads. The official validator and Grove own their value rules.
private struct ItemExtension: Decodable {
    // The pinned Grove modules keep these canonical URLs private.
    private static let urls: Set<String> = [
        QuestionnaireExtensionBoundary.observationExtract,
        "http://hl7.org/fhir/uv/sdc/StructureDefinition/sdc-questionnaire-observation-extract-category",
        "http://hl7.org/fhir/StructureDefinition/questionnaire-unit",
        "http://hl7.org/fhir/StructureDefinition/questionnaire-unitOption",
        QuestionnaireDecimalScale.extensionURL
    ]

    init(from decoder: any Decoder) throws {
        let url = try decoder.container(keyedBy: QuestionnaireExtensionBoundary.Member.self)
            .decodeIfPresent(String.self, forKey: .url)
        if url.map(Self.urls.contains) != true {
            try QuestionnaireExtensionBoundary.report(.itemExtension, at: decoder.codingPath, in: decoder)
        }
        try QuestionnaireExtensionBoundary.check(decoder) { _ in nil }
    }
}


/// Checks extension locations, including primitive metadata that a renderer could ignore.
///
/// Admits resource extensions checked by execution policy, allowlisted item declarations, and standard translations
/// on strings Grove renders. Typed FHIR decoding and Grove conversion follow this traversal of the original bytes.
struct QuestionnaireExtensionBoundary: Decodable {
    enum Violation: String, CaseIterable {
        case extensionLocation = "extension-location"
        case itemExtension = "item-extension"
        case modifierExtension = "modifier-extension"
        case translationOnly = "translation-only"
        case translationPart = "translation-part"
        case nestingDepth = "nesting-depth"
        case structure = "resource-structure"

        var message: String {
            switch self {
            case .extensionLocation:
                "Extensions are not supported at this location."
            case .itemExtension:
                "This item extension is not supported."
            case .modifierExtension:
                "Modifier extensions are not supported."
            case .translationOnly:
                "A displayed string can carry only standard translation extensions."
            case .translationPart:
                "A translation has only a lang and a content part, without extensions of their own."
            case .nestingDepth:
                "The resource nests more than 64 levels deep."
            case .structure:
                "An element with extensions does not have the structure FHIR defines for it."
            }
        }
    }

    /// Collects every violation of one traversal; without a collector the first violation throws.
    private final class Collector: @unchecked Sendable {
        var diagnostics: [ValidationDiagnostic] = []
    }

    fileprivate struct Member: CodingKey {
        static let url = Self(stringValue: "url")

        let stringValue: String
        var intValue: Int? { nil }

        init(stringValue: String) {
            self.stringValue = stringValue
        }

        init?(intValue: Int) {
            self.init(stringValue: String(intValue))
        }
    }

    /// Marks an item whose answer becomes an observation.
    static let observationExtract = "http://hl7.org/fhir/uv/sdc/StructureDefinition/sdc-questionnaire-observationExtract"

    // swiftlint:disable:next force_unwrapping
    private static let collectorKey = CodingUserInfoKey(rawValue: "questionnaireExtensionBoundary")!

    /// The strings of the resource and of an item that the pinned Grove converter reads with their translations.
    private static let resourceStrings: Set<[String]> = [
        ["_title"], ["_description"], ["_purpose"],
        ["useContext", "code", "_display"],
        ["useContext", "valueCodeableConcept", "coding", "_display"], ["useContext", "valueCodeableConcept", "_text"],
        ["useContext", "valueQuantity", "_unit"], ["useContext", "valueRange", "low", "_unit"],
        ["useContext", "valueRange", "high", "_unit"], ["useContext", "valueReference", "_display"]
    ]
    private static let itemStrings: Set<[String]> = [
        ["_text"], ["_prefix"], ["code", "_display"], ["answerOption", "_valueString"], ["answerOption", "valueCoding", "_display"]
    ]

    init(from decoder: any Decoder) throws {
        try Self.check(decoder) { path in
            if path.isEmpty {
                Self.self
            } else if Self.isItem(at: path) {
                [ItemExtension].self
            } else if Self.displaysText(at: path) {
                [Translation].self
            } else {
                nil
            }
        }
    }

    /// A Questionnaire item path consists entirely of one or more `item[index]` steps.
    private static func isItem(at path: [any CodingKey]) -> Bool {
        guard !path.isEmpty, path.count.isMultiple(of: 2) else {
            return false
        }
        return stride(from: 0, to: path.count, by: 2).allSatisfy { index in
            path[index].stringValue == "item" && path[index + 1].intValue != nil
        }
    }

    /// Every extension of a JSON resource placed where it is not admitted, with its FHIRPath.
    ///
    /// Text that is not JSON yields no findings here; the validator reports it.
    static func violations(in bytes: Data) -> [ValidationDiagnostic] {
        let collector = Collector()
        let decoder = JSONDecoder()
        decoder.userInfo[collectorKey] = collector
        do {
            _ = try decoder.decode(Self.self, from: bytes)
        } catch DecodingError.dataCorrupted(let context) where context.codingPath.isEmpty {
            // Not JSON at all.
        } catch {
            collector.diagnostics.append(.trove(Violation.structure.rawValue, path: "Questionnaire", message: Violation.structure.message))
        }
        return collector.diagnostics
    }

    /// The FHIRPath of a coding path: `[item, 0, _text]` as `Questionnaire.item[0].text`.
    static func path(_ codingPath: [any CodingKey]) -> String {
        codingPath.reduce(into: "Questionnaire") { path, key in
            if let index = key.intValue {
                path += "[\(index)]"
            } else {
                path += "." + (key.stringValue.hasPrefix("_") ? String(key.stringValue.dropFirst()) : key.stringValue)
            }
        }
    }

    fileprivate static func report(_ violation: Violation, at codingPath: [any CodingKey], in decoder: any Decoder) throws {
        guard let collector = decoder.userInfo[collectorKey] as? Collector else { throw QuestionnaireValidationService.unsupported }
        collector.diagnostics.append(.trove(violation.rawValue, path: path(codingPath), message: violation.message))
    }

    /// Walks an element, decoding the value of its `extension` as the type `extensions` admits at its path.
    fileprivate static func check(_ decoder: any Decoder, extensions: ([any CodingKey]) -> (any Decodable.Type)?) throws {
        guard decoder.codingPath.count <= 64 else {
            try report(.nestingDepth, at: decoder.codingPath, in: decoder)
            return
        }
        if let container = try? decoder.container(keyedBy: Member.self) {
            for member in container.allKeys {
                switch member.stringValue {
                case "modifierExtension":
                    try report(.modifierExtension, at: decoder.codingPath + [member], in: decoder)
                case "extension":
                    guard let admitted = extensions(decoder.codingPath) else {
                        try report(.extensionLocation, at: decoder.codingPath + [member], in: decoder)
                        continue
                    }
                    _ = try container.decode(admitted, forKey: member)
                default:
                    _ = try container.decode(Self.self, forKey: member)
                }
            }
        } else if var container = try? decoder.unkeyedContainer() {
            while !container.isAtEnd {
                _ = try container.decode(Self.self)
            }
        }
    }

    /// Whether the path names the primitive extensions (`_element`) of a string that Grove renders in the participant's
    /// language: the title, description and purpose, use-context displays, and an item's text, prefix, code displays
    /// and answer option displays and string values.
    private static func displaysText(at path: [any CodingKey]) -> Bool {
        let names = path.filter { $0.intValue == nil }.map(\.stringValue)
        let depth = names.prefix { $0 == "item" }.count
        return depth == 0 ? resourceStrings.contains(names) : itemStrings.contains(Array(names.dropFirst(depth)))
    }
}
