//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Fluent
import Foundation
import Testing
import TroveAPIServer
@testable import TroveServer
import VaporTesting


/// The pinned official validator checks the Grove Questionnaire profile, including `qg-translation-1`.
/// Trove does not repeat those rules; this lane shows that multilingual resources pass and violations fail through it.
struct MultilingualQuestionnaireValidationTests {
    private static var authority: GrantorAuthorityProvider {
        .init { actor in
            .init(issuer: actor.issuer, subject: actor.subject, enabled: true, roles: [TestApp.researcherRole], groups: ["/Test Group/admin"])
        }
    }

    /// The German fixture with its title's translation edited by `change`.
    private static func germanFixture(changingTitleTranslations change: (inout [[String: Any]]) -> Void) throws -> Data {
        let fixture = try #require(try MultilingualQuestionnaireFixture.all().first { $0.translationLanguage == "de" })
        var resource = try #require(try JSONSerialization.jsonObject(with: fixture.bytes()) as? [String: Any])
        var title = try #require(resource["_title"] as? [String: Any])
        var translations = try #require(title["extension"] as? [[String: Any]])
        change(&translations)
        title["extension"] = translations
        resource["_title"] = title
        return try JSONSerialization.data(withJSONObject: resource)
    }

    /// The validator accepts the unchanged fixture and rejects both `qg-translation-1` violations, a translation into
    /// the base language and a second translation into one language, naming the invariant in an error finding.
    private static func expectTranslationViolationsFail(validator: FHIRValidationClient) async throws {
        let fixture = try #require(try MultilingualQuestionnaireFixture.all().first { $0.translationLanguage == "de" })
        let accepted = try await validator.validateQuestionnaire(fixture.bytes())
        #expect(accepted.status == .valid, "\(accepted.diagnostics)")
        #expect(!accepted.diagnostics.contains { $0.severity == .error })
        let violations = [
            try germanFixture { translations in
                var parts = translations[0]["extension"] as? [[String: Any]] ?? []
                parts[0]["valueCode"] = "en-US"
                translations[0]["extension"] = parts
            },
            try germanFixture { translations in
                translations.append(translations[0])
            }
        ]
        for bytes in violations {
            let result = try await validator.validateQuestionnaire(bytes)
            #expect(result.status == .invalid)
            #expect(result.diagnostics.contains {
                $0.severity == .error && $0.source == .fhir && ($0.rule + $0.message).contains("qg-translation-1")
                    && $0.path.hasPrefix("Questionnaire")
            }, "\(result.diagnostics)")
        }
    }

    /// The component operation returns the same findings for a stored resource, without staging anything.
    private static func expectComponentValidationReportsTheInvariant(app: Application, study: Study, token: String?) async throws {
        let component = Component(
            studyId: try study.requireId(),
            data: .questionnaire(.init(questionnaire: String(decoding: try germanFixture { $0.append($0[0]) }, as: UTF8.self))),
            name: "Conflicting translations"
        )
        try await component.create(on: app.db)
        let validation = try await app.sendRequest(
            .POST,
            "\(apiBasePath)/studies/\(study.requireId())/components/\(component.requireId())/validations",
            beforeRequest: { request in request.bearerAuth(token) }
        )
        try #require(validation.status == .ok)
        let result = try validation.content.decode(Components.Schemas.QuestionnaireValidation.self)
        #expect(result.status == .invalid)
        #expect(result.validatorIdentity == Environment.get("FHIR_VALIDATOR_IDENTITY"))
        #expect(result.diagnostics.contains { ($0.rule + $0.message).contains("qg-translation-1") })
    }

    private static func validateComponent(
        _ componentID: UUID, study: UUID, app: Application, token: String?
    ) async throws -> Components.Schemas.QuestionnaireValidation {
        let response = try await app.sendRequest(
            .POST,
            "\(apiBasePath)/studies/\(study)/components/\(componentID)/validations",
            beforeRequest: { request in request.bearerAuth(token) }
        )
        try #require(response.status == .ok)
        return try response.content.decode(Components.Schemas.QuestionnaireValidation.self)
    }

    private static func saveDraft(
        _ text: String, study: Study, app: Application, token: String?
    ) async throws -> Components.Schemas.QuestionnaireComponentResponse {
        let response = try await app.sendRequest(
            .POST,
            "\(apiBasePath)/studies/\(study.requireId())/components/questionnaire",
            beforeRequest: { request in
                request.bearerAuth(token)
                request.headers.replaceOrAdd(name: "If-Match", value: "\"\(study.draftRevision)\"")
                try request.encodeJSONBody(Components.Schemas.QuestionnaireComponentInput(name: "Café", data: .init(questionnaire: text)))
            }
        )
        try #require(response.status == .created)
        let stored = try response.content.decode(Components.Schemas.QuestionnaireComponentResponse.self)
        #expect(Data(stored.data.questionnaire.utf8) == Data(text.utf8) && stored.languageApprovals.isEmpty)
        #expect(stored.sha256 == FHIRValidationClient.digest(Data(text.utf8)))
        return stored
    }

    private static func expectAuthoringFinding(
        _ authoring: Components.Schemas.QuestionnaireValidation, official: FHIRValidationClient.AuthoringResult
    ) throws {
        let errors = authoring.diagnostics.filter { $0.severity == .error }
        if official.status == .valid {
            try #require(errors.count == 1)
            let finding = try #require(errors.first)
            #expect(finding.source == .trove && finding.rule == "status-active" && finding.path == "Questionnaire.status")
        } else {
            let finding = try #require(official.diagnostics.first {
                $0.severity == .error && $0.source == .fhir && $0.path == "Questionnaire.status"
            })
            #expect(errors.contains(finding))
        }
    }

    private static func checkBoundary(bytes: Data, isDraft: Bool) async throws {
        try #require(Environment.get("FHIR_VALIDATOR_URL") != nil)
        let identity = try #require(Environment.get("FHIR_VALIDATOR_IDENTITY"))
        let text = try #require(String(data: bytes, encoding: .utf8))
        try #require(Data(text.utf8) == bytes)
        let digest = FHIRValidationClient.digest(bytes)

        try await TestApp.withApp(grantorAuthority: Self.authority) { app, token in
            let token = try #require(token)
            let official = try await FHIRValidationClient(application: app).validateQuestionnaire(bytes)
            try #require(official.validatorIdentity == identity)
            try #require(official.status == (isDraft ? .valid : .invalid), "\(official.diagnostics)")

            let group = try await GroupFixtures.createGroup(on: app.db)
            let study = try await StudyFixtures.createStudy(on: app.db, groupId: group.requireId())
            let studyID = try study.requireId()
            let initialRevision = study.draftRevision
            let saved = try await Self.saveDraft(text, study: study, app: app, token: token)
            let persisted = try await Self.readDraft(matching: saved, studyID: studyID, on: app, token: token)
            let componentID = try saved.id.requireId()
            let persistedRevision = try #require(persisted.draftRevision)
            try #require(try persistedRevision.requireId() != initialRevision)
            let authoring = try await Self.validateComponent(componentID, study: studyID, app: app, token: token)
            try #require(authoring.status == .invalid && authoring.sha256 == digest && authoring.validatorIdentity == identity)
            try #require(UUID(uuidString: authoring.componentId) == componentID)
            try #require(authoring.draftRevision == persistedRevision)
            try Self.expectAuthoringFinding(authoring, official: official)

            try await Self.expectPublicationBlocked(authoring, revision: persistedRevision, studyID: studyID, on: app, token: token)
            let restored = try await Self.readDraft(matching: persisted, studyID: studyID, on: app, token: token)
            #expect(restored.draftRevision == persistedRevision)
        }
    }

    private static func expectPublicationBlocked(
        _ authoring: Components.Schemas.QuestionnaireValidation, revision: String, studyID: UUID, on app: Application, token: String
    ) async throws {
        let componentID = try authoring.componentId.requireId()
        try #require(try await QuestionnaireLanguageApproval.query(on: app.db).count() == 0)
        // Satisfy the independent language gate for the exact bytes that just failed validation.
        try await StudyFixtures.approveAdministrationLanguages(studyID: studyID, on: app.db)
        let approvals = try await QuestionnaireLanguageApproval.query(on: app.db).all()
        let approval = try #require(approvals.first)
        try #require(approvals.count == 1 && approval.componentID == componentID && approval.sha256 == authoring.sha256)

        let publication = try await PublicationReadinessTests.validate(studyID, revision: revision, app: app, token: token)
        #expect(publication.status == .invalid && publication.candidate == nil && publication.draftRevision == revision)
        let questionnaireBlockers = authoring.diagnostics.filter { $0.severity == .error }.map { $0.concerning(component: componentID) }
        #expect(publication.blockers == questionnaireBlockers, "\(publication.blockers)")
        let evidence = try #require(publication.questionnaires.first { $0.componentId == authoring.componentId })
        #expect(evidence.status == .invalid && evidence.sha256 == authoring.sha256)
        try #require(evidence.administrationLanguages.count == 1)
        let language = try #require(evidence.administrationLanguages.first)
        #expect(language.language == "en-US" && language.approved && language.translationComplete)
        #expect(language.approvalId == (try approval.requireId().uuidString))
        #expect(try await QuestionnaireLanguageApproval.query(on: app.db).count() == 1)
        #expect(try await StudyPublicationCandidate.query(on: app.db).count() == 0)
        #expect(try await PublishedStudy.query(on: app.db).count() == 0)
    }

    private static func readDraft(
        matching previous: Components.Schemas.QuestionnaireComponentResponse, studyID: UUID, on app: Application, token: String
    ) async throws -> Components.Schemas.QuestionnaireComponentResponse {
        let restored = try await PublicationReadinessTests.questionnaire(studyID, previous.id.requireId(), app: app, token: token)
        #expect(restored.id == previous.id)
        #expect(restored.sha256 == previous.sha256)
        #expect(Data(restored.data.questionnaire.utf8) == Data(previous.data.questionnaire.utf8))
        return restored
    }

    @Test(.enabled(if: Environment.get("TROVE_TEST_VALIDATOR_ASSETS") != nil, "Requires the isolated pinned full validator"))
    func fullValidatorAcceptsBilingualQuestionnairesAndRejectsConflictingTranslations() async throws {
        try #require(Environment.get("FHIR_VALIDATOR_URL") != nil && Environment.get("FHIR_VALIDATOR_IDENTITY") != nil)
        let fixtures = try MultilingualQuestionnaireFixture.all()
        try await TestApp.withApp(grantorAuthority: Self.authority) { app, token in
            let group = try await GroupFixtures.createGroup(on: app.db)
            let study = try await StudyFixtures.createStudy(on: app.db, groupId: try group.requireId())
            var components: [UUID: MultilingualQuestionnaireFixture] = [:]
            for fixture in fixtures {
                let component = Component(studyId: try study.requireId(), data: .questionnaire(try fixture.content()), name: fixture.file)
                try await component.create(on: app.db)
                components[try component.requireId()] = fixture
            }
            try await StudyFixtures.approveAdministrationLanguages(studyID: study.requireId(), on: app.db)

            let response = try await app.sendRequest(.POST, "\(apiBasePath)/studies/\(study.requireId())/draft/validations", beforeRequest: { request in
                request.bearerAuth(token)
                request.headers.replaceOrAdd(name: "If-Match", value: "\"\(study.draftRevision)\"")
            })
            try #require(response.status == .created, "\(response.status) \(response.body.string)")
            let report = try response.content.decode(Components.Schemas.StudyDraftValidation.self)
            #expect(report.status == .valid && report.candidate != nil && report.blockers.isEmpty)
            #expect(report.questionnaires.count == fixtures.count)
            for evidence in report.questionnaires {
                let componentId = try #require(UUID(uuidString: evidence.componentId))
                let fixture = try #require(components[componentId])
                #expect(evidence.sha256 == ArtifactStore.digest(try fixture.bytes()))
                #expect(evidence.language == fixture.language)
                #expect(evidence.translationLanguages == fixture.translationLanguages)
            }

            try await Self.expectTranslationViolationsFail(validator: FHIRValidationClient(application: app))

            try await Self.expectComponentValidationReportsTheInvariant(app: app, study: study, token: token)
        }
    }

    @Test(
        .enabled(if: Environment.get("TROVE_TEST_VALIDATOR_ASSETS") != nil, "Requires the isolated pinned full validator"),
        arguments: ["draft", "not-a-fhir-status"]
    )
    func distinguishesGuideInvalidFromNotExecutableAtPublication(status: String) async throws {
        let fixture = try PublicationReadinessTests.germanFixture()
        let parts = String(decoding: try fixture.bytes(), as: UTF8.self).components(separatedBy: #""status": "active""#)
        try #require(parts.count == 2)
        let text = parts.joined(separator: #""status": "\#(status)""#)
        try await Self.checkBoundary(bytes: Data(text.utf8), isDraft: status == "draft")
    }

    @Test(
        .enabled(if: Environment.get("TROVE_TEST_UNIT12_TERMINOLOGY") == "1", "Requires the pinned validator with LOINC and UCUM"),
        arguments: [true, false]
    )
    func browserConformanceDraftPublicationBoundary(isDraft: Bool) async throws {
        let url = try #require(Bundle.module.url(forResource: "unit12-conformance-draft", withExtension: "json", subdirectory: "HomeVitals"))
        let saved = try Data(contentsOf: url)
        try #require(saved.count == 4131)
        try #require(FHIRValidationClient.digest(saved) == "96859bdae2a98e6254db0c6b1728a22840c0c3ad253bfee61b16e7654f527db2")
        try #require(FHIRValidationClient.contractRevision == "9c640937afaae15933bd40e08262b739cd663ceb")
        if isDraft {
            try await Self.checkBoundary(bytes: saved, isDraft: true)
        } else {
            let text = try #require(String(data: saved, encoding: .utf8))
            let parts = text.components(separatedBy: #""status": "draft""#)
            try #require(parts.count == 2)
            let malformed = Data(parts.joined(separator: #""status": "not-a-fhir-status""#).utf8)
            try #require(FHIRValidationClient.digest(malformed) == "08a3126cd9a5caaa78829e9986e6dbfbf12cb9bd77738a78be2625fff42b8f31")
            try await Self.checkBoundary(bytes: malformed, isDraft: false)
        }
    }
}
