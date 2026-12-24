// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import TroveAPIServer


/// Every item text and answer option display, in every questionnaire language, must be an exact excerpt of an
/// extracted source passage. Wording that differs from the source cannot be cited and blocks the candidate.
enum AuthoringCitations {
    struct Wording: Hashable {
        let item: String
        let option: String?
        let language: String
    }

    /// The wording a questionnaire states, keyed by item, answer option and language.
    private struct Statement {
        let base: String
        let languages: Set<String>
        let allowMissingTranslations: Bool
        var wording: [Wording: String] = [:]

        /// Records the base wording of `field` and each of its translations. A wording present in only some
        /// languages is rejected rather than left to fall back.
        mutating func collect(_ element: [String: Any], field: String, item: String, option: String?) throws {
            let incomplete = ServerError.badRequest("Item \(item) requires its wording in every questionnaire language")
            var texts: [String: String] = [:]
            if let text = element[field] as? String {
                texts[base] = text
            }
            let extensions = (element["_" + field] as? [String: Any])?["extension"] as? [[String: Any]] ?? []
            for translation in extensions where translation["url"] as? String == QuestionnaireLanguages.translationURL {
                let parts = translation["extension"] as? [[String: Any]] ?? []
                guard let language = parts.first(where: { $0["url"] as? String == "lang" })?["valueCode"] as? String,
                      let content = parts.first(where: { $0["url"] as? String == "content" })?["valueString"] as? String,
                      texts.updateValue(content, forKey: language) == nil else {
                    throw incomplete
                }
            }
            guard !texts.isEmpty else {
                return
            }
            let complete = Set(texts.keys) == languages || allowMissingTranslations && texts[base] != nil
            guard complete, texts.values.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
                throw incomplete
            }
            for (language, text) in texts {
                guard wording.updateValue(text, forKey: Wording(item: item, option: option, language: language)) == nil else {
                    throw ServerError.badRequest("Item \(item) repeats a link identifier or answer option")
                }
            }
        }

        mutating func collect(item: [String: Any]) throws {
            guard let id = item["linkId"] as? String else {
                throw AuthoringCitations.invalid
            }
            try collect(item, field: "text", item: id, option: nil)
            for option in item["answerOption"] as? [[String: Any]] ?? [] {
                if let coding = option["valueCoding"] as? [String: Any] {
                    guard let code = coding["code"] as? String else {
                        throw AuthoringCitations.invalid
                    }
                    try collect(coding, field: "display", item: id, option: code)
                } else if let value = option["valueString"] as? String {
                    try collect(option, field: "valueString", item: id, option: value)
                }
            }
        }
    }

    private static let invalid = ServerError.badRequest(
        "Each item and answer option wording requires an exact excerpt from an identified source passage"
    )

    static func check(
        _ proposal: Components.Schemas.AuthoringCandidateInput,
        passages: [Components.Schemas.AuthoringPassage],
        allowMissingTranslations: Bool = false
    ) throws {
        let bytes = Data(proposal.instrument.data.questionnaire.utf8)
        guard (1...262_144).contains(bytes.count), (1...8).contains(proposal.scenarios.count),
              proposal.scenarios.allSatisfy({ (1...65_536).contains($0.response.utf8.count) }),
              proposal.unresolved.count <= 64, (1...256).contains(proposal.citations.count),
              let form = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any], form["resourceType"] as? String == "Questionnaire",
              let base = form["language"] as? String, !base.isEmpty, let items = form["item"] as? [[String: Any]] else {
            throw ServerError.badRequest("Invalid candidate or scenario bounds")
        }
        var locations: [String: Data] = [:]
        for passage in passages {
            guard locations.updateValue(Data(passage.text.utf8), forKey: passage.location) == nil else {
                throw invalid
            }
        }
        var statement = Statement(
            base: base,
            languages: Set([base] + QuestionnaireLanguages(bytes).translations),
            allowMissingTranslations: allowMissingTranslations
        )
        var pending = items
        while let item = pending.popLast() {
            pending.append(contentsOf: item["item"] as? [[String: Any]] ?? [])
            try statement.collect(item: item)
        }
        try checkCitations(proposal.citations, statement: statement, locations: locations, form: form, bytes: bytes)
    }

    private static func checkCitations(
        _ citations: [Components.Schemas.AuthoringCandidateInput.CitationsPayloadPayload],
        statement: Statement,
        locations: [String: Data],
        form: [String: Any],
        bytes: Data
    ) throws {
        var cited = Set<Wording>()
        var citedPaths: [String: Set<String>] = [:]
        let displayed = QuestionnaireTranslationCoverage.displayedPaths(in: bytes)
        for citation in citations {
            guard (1...4096).contains(citation.quote.utf8.count), let passage = locations[citation.location],
                  passage.contains(Data(citation.quote.utf8)) else { throw invalid }
            if let path = citation.path {
                guard citation.linkId == nil, citation.option == nil, displayed.contains(path),
                      let wording = try HostedAuthoringCorrection.metadataTranslation(in: form, path: path, language: citation.language),
                      citation.quote.utf8.elementsEqual(wording.utf8),
                      citedPaths[path, default: []].insert(citation.language).inserted else { throw invalid }
            } else {
                guard let item = citation.linkId else { throw invalid }
                let key = Wording(item: item, option: citation.option, language: citation.language)
                guard let wording = statement.wording[key], citation.quote.utf8.elementsEqual(wording.utf8) else { throw invalid }
                cited.insert(key)
            }
        }
        guard cited == Set(statement.wording.keys) else { throw invalid }
    }
}
