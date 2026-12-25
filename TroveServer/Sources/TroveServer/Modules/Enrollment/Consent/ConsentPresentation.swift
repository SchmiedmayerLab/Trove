//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Crypto
import Foundation
import GroveLocalization
import TroveAPIServer


/// An exact localized presentation derived only from retained publication content.
struct ConsentPresentation: Sendable {
    let presentationID: UUID
    let revision: Int
    let locale: String
    let markdown: String
    let digest: String

    private let requirements: ConsentResponseRequirements

    init(published: PublishedStudy, locale: String) throws {
        guard let id = published.id, published.revision > 0 else {
            throw ServerError.conflict("An approved consent presentation is unavailable for this publication")
        }
        // Consent binds the exact text that was shown, so this lookup matches no other locale.
        // `locale(for:sourceLanguage:in:)` selects the text to show.
        guard let markdown = published.consentSnapshot.first(where: { $0.key.description == locale })?.value else {
            throw ServerError.conflict("The requested consent presentation locale is unavailable")
        }
        let requirements: ConsentResponseRequirements
        do {
            requirements = try ConsentResponseRequirements(markdown: markdown)
        } catch {
            throw ServerError.conflict("The approved consent presentation cannot be validated")
        }
        self.presentationID = id
        self.revision = published.revision
        self.locale = locale
        self.markdown = markdown
        self.digest = SHA256.hash(data: Data(markdown.utf8)).map { String(format: "%02x", $0) }.joined()
        self.requirements = requirements
    }

    func validate(presentationID: UUID, locale: String, digest: String, responses: UserResponses) throws {
        guard presentationID == self.presentationID, locale == self.locale, digest == self.digest else {
            throw ServerError.conflict("Consent presentation does not match the reviewed publication")
        }
        do {
            try requirements.validate(responses)
        } catch {
            throw ServerError.badRequest("Consent responses do not satisfy the approved presentation")
        }
    }
}


extension ConsentPresentation {
    /// The published consent locale to show to a participant.
    ///
    /// The order is the requested locale, the requested language in another region, English in any region and the study's
    /// main language. A study without any of them shows its first locale, so that every published consent can be read.
    static func locale(
        for requested: String, sourceLanguage: LanguageTag, in snapshot: LocalizationsDictionary<String>
    ) -> LocalizationKey? {
        let locales = snapshot.map(\.key).sorted { $0.description < $1.description }
        let languages = [requested, "en", sourceLanguage.rawValue].map { Locale.Language(identifier: $0) }
        return languages.lazy.compactMap { bestMatch(for: $0, in: locales) }.first ?? locales.first
    }

    private static func bestMatch(for language: Locale.Language, in locales: [LocalizationKey]) -> LocalizationKey? {
        // Without a region, Grove's score compares only the language and never accepts a match of the region alone.
        let anyRegion = Locale.Language(languageCode: language.languageCode)
        // A language without a region prefers its likely one, such as `en-US` for `en`.
        let likely = Locale.Language(identifier: language.maximalIdentifier)
        // Grove's score ignores the script, so `sr-RS` would also match `sr-Latn-RS`.
        let sameScript = locales.filter { $0.hasLanguageAndScript(of: language) }
        return sameScript.first { $0.score(against: likely, using: .requirePerfectMatch) == 1 }
            ?? sameScript.first
            ?? locales.first { $0.score(against: anyRegion, using: .requirePerfectMatch) > 0 }
    }

    static func markdown(content: ConsentContent) -> String {
        "---\ntitle: \(yamlEscape(content.title))\nversion: 1.0.0\n---\n\(content.content)"
    }

    /// Preserves the existing bundle format. Grove currently reads frontmatter values
    /// literally; quoted-scalar decoding needs a coordinated Grove change, not a rewrite
    /// of retained presentations. This renderer is used only when creating publications.
    static func yamlEscape(_ value: String) -> String {
        let specialChars = ":{}[]#&*!|>'\"%@`"
        let needsQuoting = value.contains(where: { specialChars.contains($0) })
            || value.contains(where: { $0.isNewline || $0 == "\t" || $0 == "\0" })
        if !needsQuoting {
            return value
        }
        let escaped = value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\r", with: "\\r")
            .replacingOccurrences(of: "\t", with: "\\t")
            .replacingOccurrences(of: "\0", with: "\\0")
        return "\"\(escaped)\""
    }
}
