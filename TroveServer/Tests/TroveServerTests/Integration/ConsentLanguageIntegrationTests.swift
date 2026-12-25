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
import GroveStudyDefinition
import Testing
import TroveAPIServer
@testable import TroveServer
import VaporTesting


struct ConsentLanguageIntegrationTests {
    private static let subject = "consent-language-participant"

    private static func german() throws -> StudyDetailData {
        .init(sourceLanguage: try #require(LanguageTag(rawValue: "de")), source: .init(title: "Studie"))
    }

    /// Changes the main language of the draft, which must not affect a publication.
    private static func makeDraftDanish(_ study: UUID, on app: Application) async throws {
        let draft = try #require(try await Study.find(study, on: app.db))
        draft.details = .init(sourceLanguage: try #require(LanguageTag(rawValue: "da")), source: .init(title: "Studie"))
        try await draft.save(on: app.db)
    }

    /// A German study with a participant enrolled in its first revision.
    private static func fixture(on app: Application, consent: [String]) async throws -> (enrollment: UUID, study: UUID) {
        let group = try await GroupFixtures.createGroup(on: app.db)
        let study = try await StudyFixtures.createStudy(on: app.db, groupId: try group.requireId())
        study.details = try german()
        try await study.save(on: app.db)
        let studyID = try study.requireId()
        try await publish(studyID, revision: 1, consent: consent, on: app)
        let participant = try await ParticipantFixtures.createParticipant(on: app.db, identityProviderId: subject)
        let enrollment = Enrollment(participantId: try participant.requireId(), studyId: studyID, currentRevision: 1)
        try await enrollment.save(on: app.db)
        return (try enrollment.requireId(), studyID)
    }

    @discardableResult
    private static func publish(_ study: UUID, revision: Int, consent: [String], on app: Application) async throws -> PublishedStudy {
        try await PublishedStudyFixtures.createPublishedStudy(
            on: app.db,
            studyId: study,
            revision: revision,
            consentSnapshot: .init(try consent.map { locale in
                (try #require(LocalizationKey(locale)), PublishedStudyFixtures.requiredConsentMarkdown + "\n\(locale)")
            }),
            sourceLanguage: "de"
        )
    }

    private static func submit(
        _ presentation: Components.Schemas.ConsentPresentationResponse,
        for enrollment: UUID,
        on app: Application,
        token: String?,
        target: PublishedStudy? = nil
    ) async throws -> HTTPStatus {
        var status = HTTPStatus.internalServerError
        try await app.test(.POST, "\(apiBasePath)/participant/enrollments/\(enrollment)/consents", beforeRequest: { request in
            request.bearerAuth(token)
            try request.encodeMultipartConsentBody(
                commandID: UUID(),
                enrollmentETag: presentation.enrollmentETag,
                consentData: ["toggles": ["agree": true], "selects": [:], "signatures": [:]],
                presentation: presentation.presentation,
                reviewedRevision: target?.revision ?? 1,
                reviewedBundleSha256: target?.bundleDigest
            )
        }) { status = $0.status }
        return status
    }

    @Test
    func aGermanStudyShowsAndRecordsItsConsentForAnEnglishProfile() async throws {
        try await TestApp.withApp(token: .participant(subject: Self.subject)) { app, token in
            // Danish comes first by name, so only the study's main language selects German.
            let (enrollment, study) = try await Self.fixture(on: app, consent: ["da-DK", "de-DE"])
            try await Self.makeDraftDanish(study, on: app)
            let shown = try await ConsentRequestFixtures.presentation(
                on: app, enrollmentID: enrollment.uuidString, token: token, locale: "en-GB"
            )
            #expect(shown.presentation.locale == "de-DE")
            #expect(shown.markdown.hasSuffix("de-DE"))
            #expect(try await Self.submit(shown, for: enrollment, on: app, token: token) == .created)
            let record = try #require(try await EnrollmentConsent.query(on: app.db).first())
            #expect(record.presentationProof.locale == "de-DE")
            #expect(record.presentationProof.digest == shown.presentation.digest)
        }
    }

    @Test
    func aPublicationKeepsItsMainLanguage() async throws {
        try await PublicationWorkflowFixtures.withApp { app, token in
            let group = try await GroupFixtures.createGroup(on: app.db)
            let study = try await StudyFixtures.createStudy(
                on: app.db,
                groupId: try group.requireId(),
                consent: .init([
                    try #require(LocalizationKey("da-DK")): ConsentContent(title: "Samtykke", content: "Tekst"),
                    try #require(LocalizationKey("de-DE")): ConsentContent(title: "Einwilligung", content: "Text")
                ]),
                readinessFacts: StudyFixtures.completeReadinessFacts(language: "de")
            )
            study.details = try Self.german()
            study.locales = Set(study.consent.map(\.key))
            try await study.save(on: app.db)
            let studyID = try study.requireId()
            let response = try await PublicationWorkflowFixtures.publish(studyID, app: app, token: token)
            #expect(response.status == .created)
            try await Self.makeDraftDanish(studyID, on: app)

            let published = try #require(try await PublishedStudy.query(on: app.db).first())
            #expect(published.sourceLanguage.rawValue == "de")
            let shown = ConsentPresentation.locale(for: "en-GB", sourceLanguage: published.sourceLanguage, in: published.consentSnapshot)
            #expect(shown?.description == "de-DE")
        }
    }

    @Test
    func aLaterRevisionSelectsItsOwnConsentLanguage() async throws {
        try await TestApp.withApp(token: .participant(subject: Self.subject)) { app, token in
            let (enrollment, study) = try await Self.fixture(on: app, consent: ["de-DE", "en-US"])
            let id = enrollment.uuidString
            let earlier = try await ConsentRequestFixtures.presentation(on: app, enrollmentID: id, token: token, locale: "en-GB")
            #expect(earlier.presentation.locale == "en-US")
            // The text of another published locale of the same revision was not shown.
            var relabelled = earlier
            relabelled.presentation.locale = "de-DE"
            #expect(try await Self.submit(relabelled, for: enrollment, on: app, token: token) == .conflict)
            let target = try await Self.publish(study, revision: 2, consent: ["de-DE"], on: app)
            #expect(try await Self.submit(earlier, for: enrollment, on: app, token: token, target: target) == .conflict)
            #expect(try await EnrollmentConsent.query(on: app.db).count() == 0)

            let later = try await ConsentRequestFixtures.presentation(on: app, enrollmentID: id, token: token, revision: 2, locale: "en-GB")
            #expect(later.presentation.locale == "de-DE")
            #expect(try await Self.submit(later, for: enrollment, on: app, token: token, target: target) == .created)
            let record = try #require(try await EnrollmentConsent.query(on: app.db).first())
            #expect(record.revision == 2)
            #expect(record.presentationProof.locale == "de-DE")
        }
    }
}
