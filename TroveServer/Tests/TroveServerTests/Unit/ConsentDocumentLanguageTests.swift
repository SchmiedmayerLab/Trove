//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Fluent
import Foundation
import GroveLocalization
import Testing
import TroveAPIServer
@testable import TroveServer
import ZIPFoundation


/// Only consent texts in the document languages of a study are published.
struct ConsentDocumentLanguageTests {
    private static func study() throws -> Study {
        let study = Study(
            groupId: UUID(),
            locales: [.enUS],
            icon: "heart",
            details: StudyDetailData(sourceLanguage: try #require(LanguageTag(rawValue: "en")), source: StudyDetailContent(title: "Synthetic Study")),
            id: UUID()
        )
        study.$components.value = []
        return study
    }

    private static func consentFiles(_ publication: StudyBundleService.Publication) throws -> [String] {
        let names = try Archive(data: publication.bundle, accessMode: .read).compactMap { $0.path.split(separator: "/").last.map(String.init) }
        return names.filter { $0.hasPrefix("Consent+") }.sorted()
    }

    @Test
    func theConsentOfARemovedLanguageIsNeitherPublishedNorShown() throws {
        let study = try Self.study()
        let german = try #require(LocalizationKey("de-DE"))
        study.consent = .init([
            .enUS: ConsentContent(title: "Consent", content: "Text"),
            german: ConsentContent(title: "Einwilligung", content: "Entfernter Text")
        ])
        let source = study.details.sourceLanguage
        try study.apply(StudyPatch(locales: [.enUS]))
        let removed = try StudyBundleService().preparePublication(from: study, revision: 1)
        #expect(removed.consent.map(\.key) == [.enUS])
        #expect(ConsentPresentation.locale(for: "de-AT", sourceLanguage: source, in: removed.consent) == .enUS)
        #expect(try Self.consentFiles(removed) == ["Consent+en-US.md"])
        #expect(study.consent[german]?.content == "Entfernter Text")

        try study.apply(StudyPatch(locales: [.enUS, german]))
        let restored = try StudyBundleService().preparePublication(from: study, revision: 2)
        #expect(restored.consent[german]?.contains("Entfernter Text") == true)
        #expect(ConsentPresentation.locale(for: "de-AT", sourceLanguage: source, in: restored.consent) == german)
        #expect(try Self.consentFiles(restored) == ["Consent+de-DE.md", "Consent+en-US.md"])
    }

    @Test
    func aBlankTextIsReportedOnlyInADocumentLanguage() throws {
        let study = try Self.study()
        let german = try #require(LocalizationKey("de-DE"))
        study.consent = .init([
            .enUS: ConsentContent(title: "Consent", content: "Text"),
            german: ConsentContent(title: "Einwilligung", content: "")
        ])
        #expect(StudyReadinessCheck.consentDiagnostics(details: study.details, consent: study.documentConsent).isEmpty)

        study.locales.insert(german)
        let restored = StudyReadinessCheck.consentDiagnostics(details: study.details, consent: study.documentConsent)
        #expect(restored.map(\.rule) == ["readiness-consent-blank"] && restored.map(\.path) == ["consent.de-DE"])
    }

    @Test(arguments: [("zh-Hant-TW", "zh-TW"), ("sr-Cyrl-RS", "sr-RS"), ("en_US", "en-US")])
    func aDocumentLanguageMatchesItsConsentInAnotherSpelling(language: String, text: String) throws {
        let study = try Self.study()
        study.locales = try JSONDecoder().decode(Set<LocalizationKey>.self, from: JSONEncoder().encode([language]))
        study.consent = try JSONDecoder().decode(
            LocalizationsDictionary<ConsentContent>.self, from: Data(#"{"\#(text)": {"title": "Consent", "content": "Text"}}"#.utf8)
        )
        #expect(study.documentConsent.map(\.key) == [try #require(LocalizationKey(text))])
    }
}
