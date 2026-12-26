//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Fluent
import Foundation
import SQLKit
import Synchronization
import Testing
import TroveAPIServer
@testable import TroveServer
import VaporTesting


struct StudyPublicationCandidateTests {
    private final class ValidationCalls: Sendable {
        private let count = Mutex(0)
        var total: Int { count.withLock { $0 } }

        var validator: FHIRValidationClient {
            FHIRValidationClient(expectedIdentity: QuestionnaireWorkerReply.identity, sendForPurpose: { purpose, bytes in
                self.count.withLock { $0 += 1 }
                return (200, try QuestionnaireWorkerReply.body(for: bytes, purpose: purpose))
            })
        }
    }

    private static let identity = QuestionnaireWorkerReply.identity
    private static var invalidSchedules: [Components.Schemas.ScheduleDefinition] {
        let dates = [Components.Schemas.DateComponents(month: 2, day: 1), .init(year: 2028, month: 2, day: 30)]
        let patterns: [Components.Schemas.RepetitionPattern] = [
            .daily(.init(_type: .daily, interval: 0, hour: 9)),
            .weekly(.init(_type: .weekly, interval: -1, hour: 9)),
            .daily(.init(_type: .daily, hour: 24)),
            .weekly(.init(_type: .weekly, hour: 9, minute: 60)),
            .monthly(.init(_type: .monthly, hour: 9, second: -1)),
            .monthly(.init(_type: .monthly, day: 0, hour: 9)),
            .monthly(.init(_type: .monthly, day: 32, hour: 9))
        ]
        return dates.map { .once(.init(_type: .once, pattern: .date(.init(_type: .date, dateComponents: $0)))) }
            + patterns.map { .repeated(.init(_type: .repeated, pattern: $0)) }
            + [.repeated(.init(_type: .repeated, pattern: .daily(.init(_type: .daily, hour: 9)), offset: .init(day: -1)))]
    }

    static var authority: GrantorAuthorityProvider {
        .init { actor in
            .init(
                issuer: actor.issuer,
                subject: actor.subject,
                enabled: true,
                roles: [TestApp.researcherRole],
                groups: ["/Test Group/admin"]
            )
        }
    }

    private static func validator(_ status: ValidationStatus = .valid) -> FHIRValidationClient {
        QuestionnaireWorkerReply.validator(
            status: status,
            diagnostics: status == .invalid ? [QuestionnaireWorkerReply.finding("Synthetic_Error")]
                : status == .incomplete ? [QuestionnaireWorkerReply.finding("Questionnaire_QR_Q_NotFound", severity: .warning)] : []
        )
    }

    @Test
    func exactHTTPRetryPreservesReviewedIdentityAfterDraftChanges() async throws {
        let calls = ValidationCalls()
        try await TestApp.withApp(validator: calls.validator, grantorAuthority: Self.authority) { app, token in
            let study = try await Self.study(on: app)
            let candidate = try await Self.validate(study, app: app, token: token)
            let first = try await Self.publish(study, validationID: candidate.id, app: app, token: token)
            #expect(first.status == .created)
            let accepted = try first.content.decode(Components.Schemas.PublishedStudyResponse.self)
            #expect(accepted.id == candidate.id)

            try await Self.editQuestionnaireToUnsupportedItem(study, app: app, token: token)
            let retried = try await Self.publish(study, validationID: candidate.id, app: app, token: token)
            #expect(retried.status == .created)
            let repeated = try retried.content.decode(Components.Schemas.PublishedStudyResponse.self)
            #expect(repeated == accepted)
            #expect(try await PublishedStudy.query(on: app.db).count() == 1)
            let stored = try #require(try await PublishedStudy.find(UUID(uuidString: candidate.id), on: app.db))
            #expect(stored.bundleDigest == candidate.bundleSha256)
            #expect(stored.artifactID == (try await StudyPublicationCandidate.find(stored.requireId(), on: app.db))?.artifactID)

            let wrongRevision = try await Self.publish(study, validationID: candidate.id, app: app, token: token, revision: UUID())
            #expect(wrongRevision.status == .preconditionFailed)
            #expect(try await PublishedStudy.query(on: app.db).count() == 1)
            #expect(calls.total == 1)
        }
    }

    @Test(arguments: [true, false])
    func firstPublicationRefusesStagedUnsupportedItemsOrChangedBytes(unsupportedItem: Bool) async throws {
        let calls = ValidationCalls()
        try await TestApp.withApp(validator: calls.validator, grantorAuthority: Self.authority) { app, token in
            let study = try await Self.study(on: app)
            let component = try await Self.questionnaireComponent(study.requireId(), on: app.db)
            if unsupportedItem {
                component.data = .questionnaire(.init(questionnaire: try Self.unsupportedQuestionnaire(component)))
                try await component.update(on: app.db)
                try await StudyFixtures.approveAdministrationLanguages(studyID: study.requireId(), on: app.db)
            }
            let candidate = try await Self.stageCandidate(study, on: app)
            try candidate.requireCurrentEvidence(validatorIdentity: Self.identity, now: Date())
            if !unsupportedItem {
                // Keep the fixture revision fixed to exercise the digest fence independently of the revision gate.
                component.data = .questionnaire(.init(questionnaire: try Self.questionnaireText(component) + "\n"))
                try await component.update(on: app.db)
            }
            let staged = try #require(try await StoredArtifact.find(candidate.artifactID, on: app.db))
            try #require(staged.state == .ready)
            let artifactCount = try await StoredArtifact.query(on: app.db).count()
            let auditCount = try await TaskCompletionFixture.count("audit_events", on: app)
            let response = try await Self.publish(study, validationID: candidate.requireId().uuidString, app: app, token: token)
            try #require(response.status == .conflict)
            #expect(response.headers.contentType?.description.hasPrefix("application/problem+json") == true)
            let problem = try JSONDecoder().decode(Components.Schemas.ProblemDetails.self, from: Data(buffer: response.body))
            #expect(problem.detail == "Questionnaire eligibility changed after validation; validate the draft again")
            #expect(try await PublishedStudy.query(on: app.db).count() == 0)
            #expect(try await StoredArtifact.query(on: app.db).count() == artifactCount)
            let artifact = try #require(try await StoredArtifact.find(candidate.artifactID, on: app.db))
            #expect(artifact.state == .ready && artifact.cleanupAfter == staged.cleanupAfter)
            #expect(try await TaskCompletionFixture.count("audit_events", on: app) == auditCount)
            #expect(calls.total == 0)
        }
    }

    @Test(arguments: invalidSchedules)
    func invalidSchedulesCannotCreatePublicationCandidates(definition: Components.Schemas.ScheduleDefinition) async throws {
        try await TestApp.withApp(validator: Self.validator(), grantorAuthority: Self.authority) { app, credential in
            let study = try await Self.study(on: app)
            let studyID = try study.requireId()
            let components = Component.query(on: app.db).filter(\.$study.$id == studyID)
            let component = try #require(try await components.first())
            let path = "\(apiBasePath)/studies/\(studyID)/components/\(try component.requireId())/schedules"
            let schedule = Components.Schemas.ComponentScheduleInput(
                scheduleDefinition: definition,
                completionPolicy: .anytime,
                notification: false
            )
            let created = try await app.sendRequest(.POST, path, beforeRequest: { request in
                request.bearerAuth(credential)
                request.headers.replaceOrAdd(name: "If-Match", value: Self.tag(study.draftRevision))
                try request.encodeJSONBody(schedule)
            })
            try #require(created.status == .created)
            let scheduleID = try created.content.decode(Components.Schemas.ComponentSchedule.self).id
            let response = try await PublicationWorkflowFixtures.validate(studyID, app: app, token: credential)
            try #require(response.status.code == 422)
            let problem = try JSONDecoder().decode(Components.Schemas.ProblemDetails.self, from: Data(response.body.readableBytesView))
            #expect(problem.detail?.contains(scheduleID.lowercased()) == true)
            #expect(try await StudyPublicationCandidate.query(on: app.db).count() == 0)
            #expect(try await StoredArtifact.query(on: app.db).count() == 0)
        }
    }

    @Test
    func draftChangeAfterValidationCannotPublishOrRetainTheArchive() async throws {
        try await TestApp.withApp(validator: Self.validator(), grantorAuthority: Self.authority) { app, token in
            let study = try await Self.study(on: app)
            let candidate = try await Self.validate(study, app: app, token: token)
            let edit = try await app.sendRequest(.PATCH, "\(apiBasePath)/studies/\(study.requireId())", beforeRequest: { request in
                request.bearerAuth(token)
                request.headers.replaceOrAdd(name: "If-Match", value: Self.tag(study.draftRevision))
                try request.encodeJSONBody(Components.Schemas.StudyPatchInput(icon: "changed-before-acceptance"))
            })
            #expect(edit.status == .ok)
            #expect(try await Self.publish(study, validationID: candidate.id, app: app, token: token).status == .preconditionFailed)
            #expect(try await PublishedStudy.query(on: app.db).count() == 0)
            #expect(try await StoredArtifact.query(on: app.db).filter(\.$state == .retained).count() == 0)
        }
    }

    @Test
    func mandatoryAuditFailureRollsBackPublicationAndArtifactRetention() async throws {
        try await TestApp.withApp(validator: Self.validator(), grantorAuthority: Self.authority) { app, token in
            let study = try await Self.study(on: app)
            let candidate = try await Self.validate(study, app: app, token: token)
            try await TestDatabase.rejectAuditInserts(on: app.db)
            #expect(try await Self.publish(study, validationID: candidate.id, app: app, token: token).status == .internalServerError)
            #expect(try await PublishedStudy.query(on: app.db).count() == 0)
            #expect(try await StoredArtifact.query(on: app.db).filter(\.$state == .ready).count() == 1)
        }
    }

    @Test(arguments: [ValidationStatus.unavailable, .incomplete, .invalid])
    func resultsOtherThanValidCannotCreateCandidateArtifactOrPublication(status: ValidationStatus) async throws {
        try await TestApp.withApp(validator: Self.validator(status), grantorAuthority: Self.authority) { app, token in
            let study = try await Self.study(on: app)
            let response = try await Self.validationResponse(study, app: app, token: token)
            #expect(response.status == .ok)
            let report = try response.content.decode(Components.Schemas.StudyDraftValidation.self)
            #expect(report.status == status)
            #expect(report.candidate == nil)
            #expect(report.questionnaires.map(\.status) == [status])
            // Each blocker names its component; the reason for a result that is neither valid nor invalid is a blocker.
            #expect(!report.blockers.isEmpty && report.blockers.allSatisfy { $0.componentId != nil && $0.severity == .error })
            let expectedRule = [.unavailable: "validator-unavailable", .incomplete: "not-evaluated", .invalid: "Synthetic_Error"][status]
            #expect(report.blockers.map(\.rule).contains(expectedRule ?? ""))
            #expect(try await StudyPublicationCandidate.query(on: app.db).count() == 0)
            #expect(try await StoredArtifact.query(on: app.db).count() == 0)
            let publication = try await app.sendRequest(.POST, "\(apiBasePath)/studies/\(study.requireId())/publish", beforeRequest: { request in
                request.bearerAuth(token)
                request.headers.replaceOrAdd(name: "If-Match", value: Self.tag(study.draftRevision))
                try request.encodeJSONBody(Components.Schemas.StudyPublicationInput(validationId: UUID().uuidString))
            })
            #expect(publication.status.code >= 400)
            #expect(try await PublishedStudy.query(on: app.db).count() == 0)
        }
    }

    @Test
    func reviewedCandidateCannotBeRewritten() async throws {
        try await TestApp.withApp(validator: Self.validator(), grantorAuthority: Self.authority) { app, token in
            let study = try await Self.study(on: app)
            let response = try await Self.validate(study, app: app, token: token)
            let candidate = try #require(try await StudyPublicationCandidate.find(UUID(uuidString: response.id), on: app.db))
            candidate.expiresAt = Date().addingTimeInterval(7200)
            await #expect(throws: (any Error).self) { try await candidate.update(on: app.db) }
            let restored = try #require(try await StudyPublicationCandidate.find(candidate.requireId(), on: app.db))
            #expect(abs(restored.expiresAt.timeIntervalSince(response.expiresAt)) < 0.001)
        }
    }
}


extension StudyPublicationCandidateTests {
    private static func tag(_ revision: UUID) -> String { "\"\(revision.uuidString)\"" }

    private static func questionnaireComponent(_ studyID: UUID, on database: any Database) async throws -> Component {
        let query = Component.query(on: database).filter(\.$study.$id == studyID)
        return try #require(try await query.first())
    }

    private static func questionnaireText(_ component: Component) throws -> String {
        guard case .questionnaire(let content) = component.data else {
            throw ServerError.internalServerError("Expected a Questionnaire test fixture")
        }
        return content.questionnaire
    }

    private static func unsupportedQuestionnaire(_ component: Component) throws -> String {
        let original = try questionnaireText(component)
        // The archive builder accepts an item definition, which publication does not support.
        let edited = original.replacingOccurrences(
            of: #""type":"integer","required":true"#,
            with: #""type":"integer","required":true,"definition":"https://example.org/StructureDefinition/synthetic#duration""#
        )
        try #require(original != edited)
        return edited
    }

    private static func editQuestionnaireToUnsupportedItem(_ study: Study, app: Application, token: String?) async throws {
        let studyID = try study.requireId()
        let component = try await questionnaireComponent(studyID, on: app.db)
        let edited = try unsupportedQuestionnaire(component)
        let path = try "\(apiBasePath)/studies/\(studyID)/components/questionnaire/\(component.requireId())"
        let response = try await app.sendRequest(.PUT, path, beforeRequest: { request in
            request.bearerAuth(token)
            request.headers.replaceOrAdd(name: "If-Match", value: tag(study.draftRevision))
            try request.encodeJSONBody(Components.Schemas.QuestionnaireComponentInput(name: component.name, data: .init(questionnaire: edited)))
        })
        try #require(response.status == .ok)
        let updated = try response.content.decode(Components.Schemas.QuestionnaireComponentResponse.self)
        #expect(updated.data.questionnaire == edited)
        let revision = try #require(updated.draftRevision.flatMap(UUID.init(uuidString:)))
        #expect(revision != study.draftRevision)
    }

    /// Stages a real archive and inserts the immutable candidate without the validation service's admission checks.
    static func stageCandidate(_ study: Study, on app: Application, createdAt: Date = Date()) async throws -> StudyPublicationCandidate {
        let studyID = try study.requireId()
        let groupID = study.$group.id
        let draft = try #require(try await StudyRepository(database: app.db).findWithComponentsAndSchedules(id: studyID))
        let publication = try StudyBundleService().preparePublication(from: draft, revision: 1)
        let snapshot = try await preGuardSnapshot(for: publication, draft: draft, on: app.db)
        let store = ArtifactStore(database: app.db, storage: app.grove[ObjectStorageService.self])
        let scope = StudyArtifactScope(studyID: studyID, groupID: groupID)
        let artifact = try await store.stage(publication.bundle, purpose: .publication, ownerID: studyID, scope: scope)
        let candidate = StudyPublicationCandidate(
            studyID: studyID,
            groupID: groupID,
            draftRevision: draft.draftRevision,
            publicationRevision: 1,
            artifact: artifact,
            validatorIdentity: identity,
            snapshot: snapshot,
            createdAt: createdAt,
            expiresAt: createdAt.addingTimeInterval(3600)
        )
        try await candidate.create(on: app.db)
        return candidate
    }

    private static func preGuardSnapshot(
        for publication: StudyBundleService.Publication, draft: Study, on database: any Database
    ) async throws -> StudyPublicationCandidate.Snapshot {
        try #require(publication.questionnaires.count == 1 && publication.taskSchedules.isEmpty)
        let instrument = try #require(publication.questionnaires.first)
        let component = try #require(draft.$components.value?.first)
        let draftBytes = try Data(questionnaireText(component).utf8)
        try #require(draftBytes == instrument.bytes)
        let digest = FHIRValidationClient.digest(instrument.bytes)
        let approvals = try await QuestionnaireLanguageApproval.inForce(componentIDs: [instrument.componentID], on: database)
        let approval = try #require(approvals.first { $0.sha256 == digest && $0.language == instrument.language })
        let language = PublishedInstrument.AdministrationLanguage(
            language: approval.language,
            approvalID: try approval.requireId(),
            approvedAt: approval.approvedAt,
            approvedBy: .init(issuer: approval.approvedByIssuer, subject: approval.approvedBySubject)
        )
        let evidence = QuestionnaireValidationService.Evidence(
            sha256: digest,
            language: instrument.language,
            translationLanguages: [],
            validatorIdentity: identity,
            contractRevision: FHIRValidationClient.contractRevision,
            executionCapability: QuestionnaireValidationService.executionCapability,
            validUntil: nil
        )
        let publishedInstrument = PublishedInstrument(
            componentID: instrument.componentID,
            sha256: digest,
            language: instrument.language,
            translationLanguages: [],
            administrationLanguages: [language]
        )
        return .init(
            metadata: publication.metadata,
            consent: publication.consent,
            visibility: publication.visibility,
            enrollmentCondition: publication.enrollmentCondition,
            collectionPolicy: publication.collectionPolicy,
            taskPlan: .init(schedules: []),
            questionnaires: [.init(componentID: instrument.componentID, validation: evidence)],
            instruments: [publishedInstrument],
            readinessFacts: draft.readinessFacts,
            sourceLanguage: draft.details.sourceLanguage,
            definitionSchemaVersion: PublicationEvidence.currentDefinitionSchemaVersion,
            contractVersion: FHIRValidationClient.contractVersion
        )
    }

    static func study(on app: Application) async throws -> Study {
        let group = try await GroupFixtures.createGroup(on: app.db)
        let study = try await StudyFixtures.createStudy(on: app.db, groupId: group.requireId())
        let componentID = UUID()
        let questionnaire = """
        {
          "resourceType":"Questionnaire","id":"\(componentID)","language":"en-US",
          "meta":{"profile":["https://grovealliance.org/fhir/questionnaire/StructureDefinition/grove-questionnaire"]},
          "extension":[{"url":"http://hl7.org/fhir/StructureDefinition/artifact-versionAlgorithm",
            "valueCoding":{"system":"http://hl7.org/fhir/version-algorithm","code":"semver"}}],
          "url":"https://example.org/fhir/Questionnaire/synthetic","version":"1.0.0",
          "title":"Synthetic Branching","status":"active","subjectType":["Patient"],
          "item":[{"linkId":"completed","text":"Completed?","type":"boolean","required":true},
            {"linkId":"duration","text":"Minutes?","type":"integer","required":true,
             "enableWhen":[{"question":"completed","operator":"=","answerBoolean":true}]}]
        }
        """
        let component = Component(
            studyId: try study.requireId(),
            data: .questionnaire(.init(questionnaire: questionnaire)),
            name: "Synthetic Questionnaire",
            id: componentID
        )
        try await component.create(on: app.db)
        try await StudyFixtures.approveAdministrationLanguages(studyID: study.requireId(), on: app.db)
        return study
    }

    private static func validationResponse(_ study: Study, app: Application, token: String?) async throws -> TestingHTTPResponse {
        try await app.sendRequest(.POST, "\(apiBasePath)/studies/\(study.requireId())/draft/validations", beforeRequest: { request in
            request.bearerAuth(token)
            request.headers.replaceOrAdd(name: "If-Match", value: tag(study.draftRevision))
        })
    }

    static func validate(_ study: Study, app: Application, token: String?) async throws -> Components.Schemas.StudyPublicationCandidate {
        let response = try await validationResponse(study, app: app, token: token)
        try #require(response.status == .created)
        let report = try response.content.decode(Components.Schemas.StudyDraftValidation.self)
        #expect(report.status == .valid && report.blockers.isEmpty)
        #expect(report.questionnaires.count == 1)
        return try #require(report.candidate)
    }

    static func publish(
        _ study: Study, validationID: String, app: Application, token: String?, revision: UUID? = nil
    ) async throws -> TestingHTTPResponse {
        try await app.sendRequest(.POST, "\(apiBasePath)/studies/\(study.requireId())/publish", beforeRequest: { request in
            request.bearerAuth(token)
            request.headers.replaceOrAdd(name: "If-Match", value: tag(revision ?? study.draftRevision))
            try request.encodeJSONBody(Components.Schemas.StudyPublicationInput(validationId: validationID))
        })
    }
}


extension StudyPublicationCandidateTests {
    @Test
    func publicationRevisionStopsAtTheExportBound() async throws {
        try await TestApp.withApp(validator: Self.validator(), grantorAuthority: Self.authority) { app, _ in
            let studyID = try await Self.study(on: app).requireId()
            let last = PublishedStudy.maximumRevision
            _ = try await PublishedStudyFixtures.createPublishedStudy(on: app.db, studyId: studyID, revision: last - 1)
            let next: @Sendable () async throws -> Int = {
                try await app.db.transaction { transaction in
                    try await StudyValidationService.nextPublicationRevision(studyID: studyID, on: transaction)
                }
            }
            #expect(try await next() == last)
            _ = try await PublishedStudyFixtures.createPublishedStudy(on: app.db, studyId: studyID, revision: last)
            await #expect {
                try await next()
            } throws: { error in
                (error as? ServerError)?.status == .conflict
            }
        }
    }
}
