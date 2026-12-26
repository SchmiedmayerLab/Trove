//
// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import GroveFHIRContract
import GroveQuestionnaire
import GroveQuestionnaireFHIR
import ModelsR4
import Testing
@testable import Trove
import UIKit


@MainActor
struct ParticipantQuestionnaireResponseTests {
    private final class ResourceAnchor {}

    private let subject = Reference(
        identifier: Identifier(system: "urn:example:participants", value: "participant-1"), type: "Patient"
    )
    private let locale = Locale(identifier: "de-DE")
    private let authored = Date(timeIntervalSince1970: 1_800_000_000)
    private let timeZone = TimeZone(secondsFromGMT: 3600) ?? .gmt

    @Test(arguments: [#""valueBoolean":true"#, #""valueCode":"independent""#])
    func extractionAddsTheLogicalPatientAsAuthor(marker: String) throws {
        let (bytes, answers) = try fixture(marker: marker)
        let context = try writerContext()
        let response = try ParticipantQuestionnaireResponse.build(
            from: answers,
            publishedQuestionnaire: bytes,
            subject: subject,
            renderedIn: locale,
            authored: (authored, timeZone),
            writerContext: { context }
        )

        #expect(response.author == response.subject)
        #expect(response.author == subject)
        #expect(response.author?.reference == nil)
        #expect(response.source == nil)
        #expect(response.language?.value?.string == "de-DE")
        #expect(response.item?.first?.item?.first?.answer?.count == 1)
        let extensions = try #require(response.extension)
        let writer = try #require(extensions.first { $0.url == QuestionnaireWriterContext.canonicalURL })
        let facts = try #require(writer.extension)
        #expect(facts.count == 3)
        #expect(facts.first { $0.url.value?.url.absoluteString == "applicationIdentifier" }?.value
            == .identifier(context.applicationIdentifier.fhirIdentifier))

        // The same answers, wording language, identifier and authored timestamp go into the staged payload.
        var expected = try original(answers)
        expected.author = subject
        expected.apply(writerContext: context)
        #expect(try encoded(response) == encoded(expected))
    }

    @Test
    func writerContextDescribesTheAppAndItsHost() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "\(UUID()).bundle", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let info = [
            "CFBundleIdentifier": "org.example.home-vitals",
            "CFBundleName": "Home Vitals Fixture",
            "CFBundleShortVersionString": "1.2.3",
            "CFBundleVersion": "45",
            "TroveQuestionnaireWriterIdentifierSystem": "https://example.org/fhir/NamingSystem/application"
        ]
        try PropertyListEncoder().encode(info).write(to: directory.appending(path: "Info.plist"))
        let fixtureBundle = Foundation.Bundle(url: directory)
        let bundle = try #require(fixtureBundle)
        let context = try ParticipantQuestionnaireResponse.currentWriterContext(bundle: bundle)
        #expect(context.applicationIdentifier == (try writerContext()).applicationIdentifier)
        #expect(context.applicationName == "Home Vitals Fixture")
        #expect(context.applicationVersion == "1.2.3")
        #expect(context.applicationBuild == "45")
        #expect(context.hostOperatingSystemName == UIDevice.current.systemName)
        #expect(context.hostModel?.isEmpty == false)
        #expect(context.hostOperatingSystemVersion?.isEmpty == false)
        #expect(throws: ExchangeIdentityError.missingIdentifierSystem) {
            try ParticipantQuestionnaireResponse.currentWriterContext(bundle: Foundation.Bundle(for: ResourceAnchor.self))
        }
    }

    @Test
    func pinnedHomeVitalsRequiresWriterFactsBeforeStaging() throws {
        let url = try #require(Foundation.Bundle(for: ResourceAnchor.self).url(forResource: "questionnaire", withExtension: "json"))
        let bytes = try Data(contentsOf: url)
        let instrument = try JSONDecoder().decode(ModelsR4.Questionnaire.self, from: bytes)
        let version = try #require(instrument.version?.value?.string)
        let answers = try makeAnswers(for: instrument, version: version)
        let administration = Locale(identifier: "en-US")
        let context = try writerContext()
        let response = try ParticipantQuestionnaireResponse.build(
            from: answers,
            publishedQuestionnaire: bytes,
            subject: subject,
            renderedIn: administration,
            authored: (authored, timeZone),
            writerContext: { context }
        )
        #expect(response.author == subject)
        #expect(response.extension?.contains { $0.url == QuestionnaireWriterContext.canonicalURL } == true)
        #expect(throws: ExchangeIdentityError.missingIdentifierSystem) {
            try ParticipantQuestionnaireResponse.build(
                from: answers,
                publishedQuestionnaire: bytes,
                subject: subject,
                renderedIn: administration,
                authored: (authored, timeZone),
                writerContext: { throw ExchangeIdentityError.missingIdentifierSystem }
            )
        }
    }

    @Test(arguments: [
        (nil as String?, "29463-7"),
        (#""valueBoolean":false"#, "29463-7"),
        (#""valueCode":"derived""#, "29463-7"),
        (#""valueBoolean":true"#, "73708-0")
    ])
    func ineligibleResponseMatchesTheOriginalBuilder(marker: String?, code: String) throws {
        let (bytes, answers) = try fixture(marker: marker, code: code)
        let response = try ParticipantQuestionnaireResponse.build(
            from: answers,
            publishedQuestionnaire: bytes,
            subject: subject,
            renderedIn: locale,
            authored: (authored, timeZone),
            writerContext: { throw ExchangeIdentityError.missingIdentifierSystem }
        )

        #expect(response.author == nil)
        #expect(response.language?.value?.string == "de-DE")
        #expect(try encoded(response) == encoded(original(answers)))
    }

    private func writerContext() throws -> QuestionnaireWriterContext {
        try QuestionnaireWriterContext(
            applicationIdentifier: BusinessIdentifier(
                system: "https://example.org/fhir/NamingSystem/application", value: "org.example.home-vitals"
            ),
            applicationName: "Home Vitals Fixture",
            applicationVersion: "1.2.3"
        )
    }

    private func original(_ answers: QuestionnaireResponses) throws -> ModelsR4.QuestionnaireResponse {
        try ResourceBuilder().response(
            from: answers, subject: subject, renderedIn: locale, authored: authored, authoredTimeZone: timeZone
        )
    }

    private func encoded(_ response: ModelsR4.QuestionnaireResponse) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return try encoder.encode(response)
    }

    private func fixture(marker: String?, code: String = "29463-7") throws -> (Data, QuestionnaireResponses) {
        let extensionJSON = marker.map { value in
            """
            {"url":"http://hl7.org/fhir/uv/sdc/StructureDefinition/sdc-questionnaire-observationExtract",\(value)},
            """
        } ?? ""
        let bytes = Data("""
            {"resourceType":"Questionnaire","id":"home-vitals","url":"https://example.org/Questionnaire/home-vitals",
             "language":"en-US","version":"1.0.0","status":"active","title":"Home Vitals",
             "_title":{"extension":[{"url":"http://hl7.org/fhir/StructureDefinition/translation","extension":[
               {"url":"lang","valueCode":"de-DE"},{"url":"content","valueString":"Vitalwerte"}
             ]}]},
             "item":[{"linkId":"measurements","type":"group","text":"Measurements","item":[
               {"linkId":"body-weight","type":"quantity","text":"Body weight",
                "code":[{"system":"http://loinc.org","code":"\(code)"}],"extension":[
                 \(extensionJSON)
                 {"url":"http://hl7.org/fhir/StructureDefinition/questionnaire-unitOption",
                  "valueCoding":{"system":"http://unitsofmeasure.org","code":"kg","display":"kg"}}
               ]}
             ]}]}
            """.utf8)
        let instrument = try JSONDecoder().decode(ModelsR4.Questionnaire.self, from: bytes)
        return (bytes, try makeAnswers(for: instrument, version: "1.0.0"))
    }

    private func makeAnswers(for instrument: ModelsR4.Questionnaire, version: String) throws -> QuestionnaireResponses {
        let form = try GroveQuestionnaire.Questionnaire(instrument, clock: .live(in: timeZone))
        let draft = try JSONDecoder().decode(QuestionnaireResponses.Draft.self, from: Data("""
            {"responsesId":"00000000-0000-0000-0000-000000000001","questionnaireId":"\(form.id)",
             "questionnaireVersion":"\(version)","savedAt":0,"responses":{"entries":{
               "body-weight":{"value":{"quantity":{"_0":118,"unitCode":"kg"}},"nestedResponses":{}}
             }}}
            """.utf8))
        return try QuestionnaireResponses(questionnaire: form, resuming: draft)
    }
}
