// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import GroveFHIRContract
import TroveAPIServer
import TroveAPITypes


/// The provider supplies only the missing wording and its passage. Trove owns the mutation target.
struct HostedAuthoringCorrection: Sendable {
    typealias Proposal = HostedAuthoringInference.Proposal

    struct Finding: Encodable, Sendable {
        let path: String
        let language: String
        let sourceWording: String
    }

    struct Reply: InferenceJSON.Fields {
        enum CodingKeys: String, CodingKey, CaseIterable { case location, quote }

        let location: String
        let quote: String
    }

    let proposal: Proposal
    let findings: [Finding]

    var finding: Finding { findings[0] }
    var count: Int { findings.count }

    /// Both callers provide validated JSON. Only unquoted number tokens are visited.
    private static func mapNumbers(_ data: Data, transform: (Data) throws -> Data) rethrows -> Data {
        var result = Data()
        var offset = data.startIndex
        var quoted = false
        var escaped = false
        while offset < data.endIndex {
            let byte = data[offset]
            if !quoted && (byte == 45 || (48...57).contains(byte)) {
                let start = offset
                offset += 1
                while offset < data.endIndex, (48...57).contains(data[offset]) || [43, 45, 46, 69, 101].contains(data[offset]) {
                    offset += 1
                }
                result.append(try transform(data.subdata(in: start..<offset)))
            } else {
                if !escaped && byte == 34 { quoted.toggle() }
                escaped = quoted && !escaped && byte == 92
                result.append(byte)
                offset += 1
            }
        }
        return result
    }

    static func next(for proposal: Proposal, passages: [HostedAuthoringInference.Passage]) throws -> Self? {
        let content = proposal.instrument.data
        let bytes = Data(content.questionnaire.utf8)
        try StrictJSONDocument.validate(bytes, rejectCanonicalAliases: true)
        try AuthoringCitations.check(proposal, passages: passages, allowMissingTranslations: true)
        let administration = try QuestionnaireAdministration.resolve(proposal.instrument.administrationLanguages, questionnaire: content)
        let languages = QuestionnaireLanguages(bytes)
        let requested = Set(administration.languages + languages.translations).subtracting([languages.base ?? ""])
        guard requested.count <= 64 else { throw HostedAuthoringInference.Rejection.invalidProposal }
        guard let root = try JSONSerialization.jsonObject(with: bytes) as? [String: Any] else {
            throw HostedAuthoringInference.Rejection.invalidProposal
        }
        var findings: [Finding] = []
        for language in requested.sorted() {
            for path in QuestionnaireTranslationCoverage.untranslated(in: bytes, language: language) {
                guard LanguageTag(rawValue: language) != nil else { throw HostedAuthoringInference.Rejection.invalidProposal }
                let target = try Target(root: root, path: path)
                try target.requireMissing(language)
                findings.append(Finding(path: path, language: language, sourceWording: target.wording))
            }
        }
        guard proposal.citations.count + findings.count <= 256 else { throw HostedAuthoringInference.Rejection.invalidProposal }
        if !findings.isEmpty {
            return Self(proposal: proposal, findings: findings)
        }
        try AuthoringCitations.check(proposal, passages: passages)
        return nil
    }

    private static func questionnaireObject(_ bytes: Data) throws -> [String: Any] {
        guard let root = try JSONSerialization.jsonObject(with: bytes) as? [String: Any] else {
            throw HostedAuthoringInference.Rejection.invalidProposal
        }
        return root
    }

    static func metadataTranslation(in root: [String: Any], path: String, language: String) throws -> String? {
        let target = try Target(root: root, path: path)
        guard target.citedItem == nil else {
            return nil
        }
        return target.translation(language)
    }

    func applying(_ reply: Reply, passages: [HostedAuthoringInference.Passage]) throws -> Proposal {
        guard (1...4096).contains(reply.quote.utf8.count), !reply.quote.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              passages.contains(where: { $0.location == reply.location && Data($0.text.utf8).contains(Data(reply.quote.utf8)) }) else {
            throw HostedAuthoringInference.Rejection.invalidProposal
        }
        var result = proposal
        result.instrument.data = .init(questionnaire: try translated([finding], quote: { _ in reply.quote }))
        let bytes = Data(proposal.instrument.data.questionnaire.utf8)
        let root = try Self.questionnaireObject(bytes)
        let target = try Target(root: root, path: finding.path)
        result.citations.append(.init(
            linkId: target.citedItem,
            path: target.citedItem == nil ? finding.path : nil,
            option: target.option,
            language: finding.language,
            location: reply.location,
            quote: reply.quote
        ))
        return result
    }

    /// Use base wording to fill the precise gaps for validation only. The preview never becomes a candidate.
    func validationPreview() throws -> Proposal {
        var preview = proposal
        preview.instrument.data = .init(questionnaire: try translated(findings, quote: \.sourceWording))
        return preview
    }

    private func translated(_ edits: [Finding], quote: (Finding) -> String) throws -> String {
        let bytes = Data(proposal.instrument.data.questionnaire.utf8)
        // Foundation can round decimals and strip their scale. Represent each numeric token by its position
        // while editing the object, then restore the original lexeme at that position in the serialized result.
        var numbers: [Data] = []
        let indexed = Self.mapNumbers(bytes) { number in
            numbers.append(number)
            return Data(String(numbers.count - 1).utf8)
        }
        var root = try Self.questionnaireObject(indexed)
        for edit in edits {
            let target = try Target(root: root, path: edit.path)
            try target.requireMissing(edit.language)
            try target.insert(quote(edit), language: edit.language, in: &root)
        }
        let data = try JSONSerialization.data(withJSONObject: root, options: .sortedKeys)
        let restored = try Self.mapNumbers(data) { index in
            guard let position = Int(String(decoding: index, as: UTF8.self)), numbers.indices.contains(position) else {
                throw HostedAuthoringInference.Rejection.invalidProposal
            }
            return numbers[position]
        }
        return String(decoding: restored, as: UTF8.self)
    }
}


extension HostedAuthoringCorrection {
    /// Paths come exclusively from the translation coverage check. Only item text and options have citation identities.
    private struct Target {
        struct Step {
            let key: String
            let index: Int?

            init(_ part: Substring) throws {
                guard let bracket = part.firstIndex(of: "[") else {
                    key = String(part)
                    index = nil
                    return
                }
                guard part.last == "]", let value = Int(part[part.index(after: bracket)...].dropLast()) else {
                    throw HostedAuthoringInference.Rejection.invalidProposal
                }
                key = String(part[..<bracket])
                index = value
            }
        }

        let steps: [Step]
        let field: String
        let wording: String
        let citedItem: String?
        let option: String?
        let metadata: Any?

        init(root: [String: Any], path: String) throws {
            let invalid = HostedAuthoringInference.Rejection.invalidProposal
            var parts = ArraySlice(path.split(separator: "."))
            guard parts.popFirst() == "Questionnaire", let last = parts.popLast() else { throw invalid }
            let field = String(last)
            var node = root
            var steps: [Step] = []
            var parentItem: String?
            for part in parts {
                let step = try Step(part)
                if let index = step.index {
                    guard let array = node[step.key] as? [[String: Any]], array.indices.contains(index) else { throw invalid }
                    node = array[index]
                } else {
                    guard let object = node[step.key] as? [String: Any] else { throw invalid }
                    node = object
                }
                steps.append(step)
                if step.key == "item" {
                    guard let id = node["linkId"] as? String else { throw invalid }
                    parentItem = id
                }
            }
            guard let text = node[field] as? String else { throw invalid }
            (citedItem, option) = try Self.citationIdentity(field: field, steps: steps, node: node, item: parentItem, wording: text)
            metadata = node["_" + field]
            self.steps = steps
            self.field = field
            wording = text
        }

        private static func citationIdentity(
            field: String, steps: [Step], node: [String: Any], item: String?, wording: String
        ) throws -> (String?, String?) {
            switch (steps.last?.key, field) {
            case ("item", "text"):
                return (item, nil)
            case ("answerOption", "valueString"):
                return (item, wording)
            case ("valueCoding", "display") where steps.dropLast().last?.key == "answerOption":
                guard let code = node["code"] as? String else { throw HostedAuthoringInference.Rejection.invalidProposal }
                return (item, code)
            default:
                return (nil, nil)
            }
        }

        func requireMissing(_ language: String) throws {
            guard let metadata else {
                return
            }
            guard let object = metadata as? [String: Any] else { throw HostedAuthoringInference.Rejection.invalidProposal }
            guard let extensions = object["extension"] else {
                return
            }
            guard let list = extensions as? [[String: Any]] else { throw HostedAuthoringInference.Rejection.invalidProposal }
            for entry in list where entry["url"] as? String == QuestionnaireLanguages.translationURL {
                let parts = entry["extension"] as? [[String: Any]]
                if parts?.contains(where: { $0["url"] as? String == "lang" && $0["valueCode"] as? String == language }) == true {
                    throw HostedAuthoringInference.Rejection.invalidProposal
                }
            }
        }

        func translation(_ language: String) -> String? {
            let extensions = (metadata as? [String: Any])?["extension"] as? [[String: Any]] ?? []
            let matches = extensions.compactMap { entry -> String? in
                guard entry["url"] as? String == QuestionnaireLanguages.translationURL,
                      let parts = entry["extension"] as? [[String: Any]],
                      parts.contains(where: { $0["url"] as? String == "lang" && $0["valueCode"] as? String == language }) else {
                    return nil
                }
                return parts.first(where: { $0["url"] as? String == "content" })?["valueString"] as? String
            }
            return matches.count == 1 ? matches.first : nil
        }

        func insert(_ text: String, language: String, in root: inout [String: Any]) throws {
            func apply(_ steps: ArraySlice<Step>, to node: inout [String: Any]) throws {
                if let step = steps.first {
                    if let index = step.index, var children = node[step.key] as? [[String: Any]], children.indices.contains(index) {
                        try apply(steps.dropFirst(), to: &children[index])
                        node[step.key] = children
                    } else if step.index == nil, var child = node[step.key] as? [String: Any] {
                        try apply(steps.dropFirst(), to: &child)
                        node[step.key] = child
                    } else {
                        throw HostedAuthoringInference.Rejection.invalidProposal
                    }
                    return
                }
                var metadata = node["_" + field] as? [String: Any] ?? [:]
                var extensions = metadata["extension"] as? [[String: Any]] ?? []
                let parts = [["url": "lang", "valueCode": language], ["url": "content", "valueString": text]]
                extensions.append(["url": QuestionnaireLanguages.translationURL, "extension": parts])
                metadata["extension"] = extensions
                node["_" + field] = metadata
            }
            try apply(steps[...], to: &root)
        }
    }
}
