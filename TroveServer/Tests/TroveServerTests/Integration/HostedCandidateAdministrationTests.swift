// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import Testing
import TroveAPIServer
@testable import TroveServer
import VaporTesting


/// A reviewed hosted authoring candidate from a scripted loopback provider is applied, published and administered.
struct HostedCandidateAdministrationTests {
    private typealias Hosted = HostedAuthoringFlowTests
    private typealias Fixture = TaskCompletionFixture

    @Test(.enabled(if: Environment.get("TROVE_TEST_VALIDATOR_ASSETS") != nil, "Requires the isolated pinned full validator"))
    func reviewedHostedCandidateIsPublishedAndAdministered() async throws {
        try #require(Environment.get("FHIR_VALIDATOR_URL") != nil && Environment.get("FHIR_VALIDATOR_IDENTITY") != nil)
        let document = try Data(contentsOf: AuthoringJobTests.fixtures.appending(path: "weekly.docx"))
        let proposal = try String(contentsOf: AuthoringJobTests.fixtures.appending(path: "weekly.json"), encoding: .utf8)
        let fixture = Hosted.Fixture(document: .init(bytes: document, format: .docx), proposal: proposal)
        let extractor = AuthoringExtractor { _, _ in .synthetic(try AuthoringJobTests.passages()) }
        let ownerGroupID = UUID()
        try await HostedAuthoringLoopback.withProvider(configure: { Hosted.configureProvider($0, fixture: fixture) }) { _, providerURL, policy in
            let route = Hosted.route(endpoint: providerURL, ownerGroupID: ownerGroupID)
            try await TestApp.withApp(
                token: .researcher(groups: Hosted.memberships),
                grantorAuthority: Hosted.authority(teamID: ownerGroupID),
                authoringExtractor: extractor,
                inferenceConnections: { app in try await Hosted.hostedRuntime(fixture.vault, app: app, route: route, policy: policy) }
            ) { app, token in
                let target = try await Self.target(fixture, route: route, app: app, token: token)
                let questionnaire = try await Self.review(target, app: app, token: token)
                #expect(await fixture.vault.sends == 1)
                try await Self.administer(questionnaire, target: target, app: app, token: token)
            }
        }
    }
}


extension HostedCandidateAdministrationTests {
    /// A study with consent and an empty Questionnaire component, an approved connection and an extracted job.
    private static func target(
        _ fixture: Hosted.Fixture, route: InferenceServingConfiguration.Route, app: Application, token: String?
    ) async throws -> Hosted.HostedJobTarget {
        let group = try await GroupFixtures.createGroup(on: app.db, id: #require(route.ownerGroupID))
        let study = try await StudyFixtures.createStudy(on: app.db, groupId: group.requireId())
        study.consent[.enUS] = ConsentContent(title: "Consent", content: PublishedStudyFixtures.requiredConsentMarkdown)
        try await study.save(on: app.db)
        let component = try await ComponentFixtures.createQuestionnaireComponent(on: app.db, studyId: study.requireId()).requireId()
        let connection = try await Hosted.approveConnection(group: group.requireId(), evidence: route.evidenceSHA256(), app: app, token: token)
        return try await .init(
            studyID: study.requireId(),
            jobID: Hosted.candidateJob(fixture, study: study, app: app, token: token),
            revision: study.draftRevision,
            componentID: component,
            connectionID: connection
        )
    }

    /// Generates the hosted candidate, checks its pinned validation and applies exactly the reviewed instrument.
    private static func review(_ target: Hosted.HostedJobTarget, app: Application, token: String?) async throws -> Data {
        let generated = try await target.hostedRequest().send(on: app, token: token)
        try #require(generated.status == .ok)
        let job = try Hosted.decoder().decode(Components.Schemas.AuthoringJob.self, from: Data(buffer: generated.body))
        let candidate = try #require(job.candidate)
        let review = try #require(job.reviewSHA256)
        let instrument = candidate.proposal.instrument
        let questionnaire = Data(instrument.data.questionnaire.utf8)
        #expect(candidate.proposal.componentId == target.componentID.uuidString)
        #expect(candidate.validation == .valid && candidate.validatorIdentity == Environment.get("FHIR_VALIDATOR_IDENTITY"))
        #expect(candidate.evidence.allSatisfy { $0.status == .valid && $0.behaviorMatched }, "\(candidate.evidence)")
        #expect(candidate.questionnaireDigest == FHIRValidationClient.digest(questionnaire))
        #expect(instrument.administrationLanguages == ["en-US", "de"])
        let path = "\(apiBasePath)/studies/\(target.studyID)/components/questionnaire/\(target.componentID)"
        let applied = try await app.sendRequest(.PUT, path) { request in
            request.bearerAuth(token)
            request.headers.replaceOrAdd(name: "If-Match", value: "\"\(target.revision)\"")
            request.headers.replaceOrAdd(name: "Trove-Authoring-Job-ID", value: target.jobID)
            request.headers.replaceOrAdd(name: "Trove-Authoring-Review-SHA256", value: review)
            try request.encodeJSONBody(instrument)
        }
        try #require(applied.status == .ok)
        #expect(try await Component.find(target.componentID, on: app.db)?.data == .questionnaire(instrument.data))
        return questionnaire
    }

    /// Publishes the applied candidate and accepts a German response to its exact published bytes.
    private static func administer(_ questionnaire: Data, target: Hosted.HostedJobTarget, app: Application, token: String?) async throws {
        try await ParticipantFixtures.createParticipant(on: app.db)
        let assignment = try await Fixture.publishAndEnroll(
            studyID: target.studyID,
            component: target.componentID,
            questionnaire: questionnaire,
            app: app,
            researcher: token,
            availability: .init(dueOnEnrollment: true)
        )
        #expect(assignment.task.sha256 == FHIRValidationClient.digest(questionnaire))
        let owner = try await Fixture.token()
        let session = try await Fixture.startHTTPSession(assignment.task, owner: owner, language: "de", on: app)
        let response = try Fixture.response(for: session)
        let accepted = try await Fixture.completeHTTP(assignment.task.id, session: session, bytes: response, bearer: owner, command: UUID(), on: app)
        try #require(accepted.status == .ok)
        let receipt = try Fixture.decode(Components.Schemas.TaskCompletionReceipt.self, from: accepted)
        #expect(receipt.taskId == assignment.task.id && receipt.language.rawValue == "de")
        #expect(receipt.questionnaireSHA256 == assignment.task.sha256 && UUID(uuidString: receipt.consentId) == assignment.consent)
        #expect(receipt.responseSHA256 == FHIRValidationClient.digest(response))
    }
}
