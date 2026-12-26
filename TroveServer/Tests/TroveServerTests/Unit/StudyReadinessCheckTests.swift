//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import GroveLocalization
import Testing
import TroveAPITypes
@testable import TroveServer


struct StudyReadinessCheckTests {
    struct MissingConsent: Sendable {
        let languages: [String]
        var texts: [String: String] = [:]
        let paths: [String]
    }

    private static func details(_ languages: [String] = ["en"]) throws -> StudyDetailData {
        let tags = try languages.map { try #require(LanguageTag(rawValue: $0)) }
        return try #require(StudyDetailData(
            sourceLanguage: tags[0], content: Dictionary(uniqueKeysWithValues: tags.map { ($0, StudyDetailContent(title: "Study")) })
        ))
    }

    private static func consent(_ texts: [String: String]) throws -> LocalizationsDictionary<ConsentContent> {
        .init(try texts.map { (try #require(LocalizationKey($0.key)), ConsentContent(title: "Consent", content: $0.value)) })
    }

    @Test
    func completeFactsPass() throws {
        #expect(StudyReadinessCheck.diagnostics(details: try Self.details(), facts: StudyFixtures.completeReadinessFacts()).isEmpty)
    }

    @Test(arguments: [
        "aims", "population", "procedures", "burden", "retention", "withdrawal", "concernRoute", "coverage", "coEnrollment"
    ])
    func eachMissingFactIsABlockerNamingItsField(fact: String) throws {
        var facts = StudyFixtures.completeReadinessFacts()
        var content = try #require(facts.content.additionalProperties["en"])
        switch fact {
        case "aims": content.aims = nil
        case "population": content.population = ""
        case "procedures": content.procedures = " \n "
        case "burden": content.burden = nil
        case "retention": content.retention = nil
        case "withdrawal": content.withdrawal = nil
        case "concernRoute": content.concernRoute = nil
        case "coverage": content.coverage = "  "
        default: content.coEnrollment = nil
        }
        facts.content.additionalProperties["en"] = content
        let diagnostics = StudyReadinessCheck.diagnostics(details: try Self.details(), facts: facts)
        #expect(diagnostics.count == 1)
        let finding = try #require(diagnostics.first)
        #expect(finding.rule == "readiness-\(fact)-missing" && finding.severity == .error && finding.source == .trove)
        #expect(finding.path == "readinessFacts.content.en.\(fact)" && finding.nextAction?.isEmpty == false)
    }

    @Test
    func aMissingConcernRouteAcceptsAnApprovedExternalRoute() throws {
        var facts = StudyFixtures.completeReadinessFacts()
        facts.content.additionalProperties["en"]?.concernRoute = nil
        let finding = try #require(StudyReadinessCheck.diagnostics(details: try Self.details(), facts: facts).first)
        #expect(finding.rule == "readiness-concernRoute-missing" && finding.path == "readinessFacts.content.en.concernRoute")
        #expect(finding.nextAction?.contains("approved external route") == true)
        #expect(finding.nextAction?.hasSuffix("in en.") == true)
    }

    @Test
    func factsInAnotherLanguageDoNotReplaceTheSourceLanguage() throws {
        let german = StudyFixtures.completeReadinessFacts(language: "de")
        let diagnostics = StudyReadinessCheck.diagnostics(details: try Self.details(["en", "de"]), facts: german)
        #expect(diagnostics.filter { $0.severity == .error }.count == 9)
        #expect(!diagnostics.contains { $0.rule == "readiness-translation-missing" })
    }

    @Test
    func otherDetailsLanguagesWithoutFactsAreAdvisories() throws {
        let diagnostics = StudyReadinessCheck.diagnostics(details: try Self.details(["en", "de"]), facts: StudyFixtures.completeReadinessFacts())
        #expect(diagnostics.map(\.rule) == ["readiness-translation-missing"])
        #expect(diagnostics.first?.severity == .warning && diagnostics.first?.path == "readinessFacts.content.de")
    }

    @Test
    func contactsNeedANameARoleAndAWayToReachThem() throws {
        var facts = StudyFixtures.completeReadinessFacts()
        facts.contacts = []
        #expect(StudyReadinessCheck.diagnostics(details: try Self.details(), facts: facts).map(\.rule) == ["readiness-contact-missing"])

        facts.contacts = [
            .init(name: "Principal Investigator", role: "Investigator", phone: "+1 650 555 0100"),
            .init(name: "", role: "Coordinator", email: "study@example.org"),
            .init(name: "Coordinator", role: "Coordinator"),
            .init(name: "Coordinator", role: "Coordinator", email: "study at example"),
            .init(name: "Coordinator", role: "Coordinator", email: "study@example")
        ]
        let diagnostics = StudyReadinessCheck.diagnostics(details: try Self.details(), facts: facts)
        #expect(diagnostics.map(\.rule) == [
            "readiness-contact-incomplete", "readiness-contact-incomplete", "readiness-contact-email", "readiness-contact-email"
        ])
        #expect(diagnostics.map(\.path) == [
            "readinessFacts.contacts[1]", "readinessFacts.contacts[2]", "readinessFacts.contacts[3].email", "readinessFacts.contacts[4].email"
        ])
    }

    @Test(arguments: [
        (["en"], ["en-US"]),
        (["en"], ["en-GB"]),
        (["en-GB"], ["en-US"]),
        (["en-GB", "de"], ["en-GB", "de-AT", "fr-FR"]),
        (["zh-Hant"], ["zh-HK"])
    ])
    func aConsentInEveryDetailsLanguagePasses(languages: [String], locales: [String]) throws {
        let consent = try Self.consent(Dictionary(uniqueKeysWithValues: locales.map { ($0, "Text") }))
        #expect(StudyReadinessCheck.consentDiagnostics(details: try Self.details(languages), consent: consent).isEmpty)
    }

    @Test(arguments: [
        MissingConsent(languages: ["en"], paths: ["consent.en-US"]),
        MissingConsent(languages: ["en"], texts: ["en-US": " \n "], paths: ["consent.en-US"]),
        MissingConsent(languages: ["en", "de"], texts: ["en-US": "Text"], paths: ["consent.de-DE"]),
        MissingConsent(languages: ["en", "de"], texts: ["de-DE": "Text"], paths: ["consent.en-US"]),
        MissingConsent(languages: ["en", "de"], paths: ["consent.de-DE", "consent.en-US"]),
        MissingConsent(languages: ["en-GB", "de"], texts: ["en-US": "Text"], paths: ["consent.de-DE"]),
        MissingConsent(languages: ["en-GB"], texts: ["en-US": ""], paths: ["consent.en-US"]),
        MissingConsent(languages: ["en-US", "en-GB"], texts: ["en-US": ""], paths: ["consent.en-US"]),
        MissingConsent(languages: ["zh-Hant"], texts: ["zh-CN": "Text"], paths: ["consent.zh-TW"])
    ])
    func aMissingOrBlankConsentIsABlockerForItsLanguage(missing: MissingConsent) throws {
        let diagnostics = StudyReadinessCheck.consentDiagnostics(
            details: try Self.details(missing.languages), consent: try Self.consent(missing.texts)
        )
        #expect(diagnostics.map(\.path) == missing.paths)
        #expect(diagnostics.allSatisfy { $0.rule == "readiness-consent-missing" && $0.severity == .error && $0.source == .trove })
    }

    @Test
    func aBlankConsentTextThatNoLanguageNeedsIsNamed() throws {
        let diagnostics = StudyReadinessCheck.consentDiagnostics(
            details: try Self.details(["en"]), consent: try Self.consent(["en-US": "Text", "en-GB": "", "fr-FR": " \n "])
        )
        #expect(diagnostics.map(\.path) == ["consent.en-GB", "consent.fr-FR"])
        #expect(diagnostics.allSatisfy { $0.rule == "readiness-consent-blank" && $0.severity == .warning && $0.nextAction != nil })
    }

    @Test
    func onlyATranslationCanBeRemovedInsteadOfWritingItsConsent() throws {
        let diagnostics = StudyReadinessCheck.consentDiagnostics(details: try Self.details(["en", "de"]), consent: .init())
        #expect(diagnostics.map(\.nextAction) == [
            "Add the document locale de-DE to the study if it is missing, and write the consent in it, or remove de from the study details.",
            "Add the document locale en-US to the study if it is missing, and write the consent in it."
        ])
    }

    @Test
    func aRegionOfTheMainLanguageIsNotOfferedForRemoval() throws {
        let diagnostics = StudyReadinessCheck.consentDiagnostics(
            details: try Self.details(["en-US", "en-GB"]), consent: try Self.consent(["en-US": ""])
        )
        #expect(diagnostics.map(\.nextAction) == [
            "Add the document locale en-US to the study if it is missing, and write the consent in it."
        ])
    }

    @Test
    func aLanguageTheBundleCannotKeyHasNoConsentFinding() throws {
        #expect(StudyReadinessCheck.consentDiagnostics(details: try Self.details(["sr-Latn"]), consent: .init()).isEmpty)
    }

    @Test
    func boundsAreEnforcedOnWrite() throws {
        try StudyFixtures.completeReadinessFacts().validate()
        var facts = StudyFixtures.completeReadinessFacts()
        facts.content.additionalProperties["en-us"] = .init(aims: "Lowercase region")
        #expect(throws: ServerError.self) { try facts.validate() }
        facts = StudyFixtures.completeReadinessFacts()
        facts.content.additionalProperties["en"]?.aims = String(repeating: "a", count: 10_001)
        #expect(throws: ServerError.self) { try facts.validate() }
        facts = StudyFixtures.completeReadinessFacts()
        facts.contacts = Array(repeating: facts.contacts[0], count: 17)
        #expect(throws: ServerError.self) { try facts.validate() }
    }
}
