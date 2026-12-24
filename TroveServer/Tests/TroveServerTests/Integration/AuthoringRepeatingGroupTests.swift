// This source file is part of the Trove open-source project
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


extension AuthoringJobTests {
    private struct RepeatingResponse: Decodable {
        let item: [Components.Schemas.QuestionnaireScenarioItem]
    }

    private static func repeatingProposal() throws -> Components.Schemas.AuthoringCandidateInput {
        try JSONDecoder().decode(
            Components.Schemas.AuthoringCandidateInput.self,
            from: Data(contentsOf: fixtures.appending(path: "repeating-medications.json"))
        )
    }

    private static func verifyRepeatingReview(
        _ reviewed: Components.Schemas.AuthoringJob, proposal: Components.Schemas.AuthoringCandidateInput, study: Study, in app: Application
    ) async throws {
        let jobID = try reviewed.id.requireId()
        let studyID = try study.requireId()
        let componentID = try proposal.componentId.requireId()
        let candidate = try #require(reviewed.candidate)
        let questionnaire = Data(proposal.instrument.data.questionnaire.utf8)
        #expect(candidate.proposal == proposal)
        #expect(Data(candidate.proposal.instrument.data.questionnaire.utf8) == questionnaire)
        #expect(candidate.questionnaireDigest == FHIRValidationClient.digest(questionnaire))
        let proposedScenario = try #require(proposal.scenarios.first)
        let retainedScenario = try #require(candidate.proposal.scenarios.first)
        #expect(Data(retainedScenario.response.utf8) == Data(proposedScenario.response.utf8))
        #expect(candidate.evidence.count == 1)
        let evidence = try #require(candidate.evidence.first)
        #expect(evidence.responseDigest == FHIRValidationClient.digest(Data(proposedScenario.response.utf8)))
        #expect(evidence.status == .valid, "\(evidence.diagnostics)")
        #expect(evidence.behaviorMatched)
        #expect(candidate.validatorIdentity == QuestionnaireWorkerReply.identity)
        #expect(evidence.validatorIdentity == QuestionnaireWorkerReply.identity)

        // The reviewed questionnaire retains repetition, which the current participant renderer does not support.
        #expect(candidate.validation == .invalid)
        #expect(candidate.diagnostics.contains {
            $0.rule == "repeats" && $0.path == "Questionnaire.item[0].repeats" && $0.severity == .error
        })
        let record = try #require(try await AuthoringJobRecord.find(jobID, on: app.db))
        let reviewSHA256 = try #require(reviewed.reviewSHA256)
        #expect(reviewSHA256 == FHIRValidationClient.digest(try #require(record.candidate)))
        do {
            _ = try await app.grove[ComponentService.self].replaceQuestionnaire(
                studyID: studyID,
                id: componentID,
                expectedRevision: study.draftRevision,
                name: proposal.instrument.name,
                content: proposal.instrument.data,
                administrationLanguages: proposal.instrument.administrationLanguages,
                authoringReview: (jobID, reviewSHA256)
            )
            Issue.record("A repeating group outside the supported execution subset was applied.")
        } catch let error as ServerError {
            #expect(error.status == .conflict)
        }
        let stored = try #require(try await Component.find(componentID, on: app.db))
        #expect(stored.data == .questionnaire(.init(questionnaire: "{}")))
        #expect(try await Study.find(studyID, on: app.db)?.draftRevision == study.draftRevision)
        #expect(try await AuthoringJobRecord.find(jobID, on: app.db)?.appliedRevision == nil)
        #expect(try await app.grove[StudyService.self].readAuthoringJob(studyID: studyID, id: jobID, cancel: false) == reviewed)
    }

    @Test
    func repeatingSourcePreservesBothScenarioOccurrences() throws {
        let proposal = try Self.repeatingProposal()
        let passages = try Self.passages("repeating-medications")
        try AuthoringCitations.check(proposal, passages: passages)
        #expect(proposal.citations.map(\.location) == ["line:3", "line:4", "line:5", "line:6", "line:9", "line:10", "line:11", "line:12"])

        let questionnaire = Data(proposal.instrument.data.questionnaire.utf8)
        let scenario = try #require(proposal.scenarios.first)
        let response = try JSONDecoder().decode(RepeatingResponse.self, from: Data(scenario.response.utf8))
        let expected: [Components.Schemas.QuestionnaireScenarioItem] = [
            .init(linkId: "medication", item: [
                .init(linkId: "name", answer: [.init(valueString: "Vitamin D")]),
                .init(linkId: "taking", answer: [.init(valueBoolean: true)]),
                .init(linkId: "doses", answer: [.init(valueInteger: 2)])
            ]),
            .init(linkId: "medication", item: [
                .init(linkId: "name", answer: [.init(valueString: "Iron")]),
                .init(linkId: "taking", answer: [.init(valueBoolean: false)])
            ])
        ]
        #expect(response.item == expected)
        let evaluation = try QuestionnaireScenarios.evaluate(questionnaire, scenarios: [.init(name: scenario.name, item: response.item)])
        #expect(evaluation.graph.complete)
        let group = try #require(evaluation.graph.nodes.first)
        #expect(group.linkId == "medication" && group.repeats)
        let result = try #require(evaluation.results.first)
        #expect(result.complete)
        #expect(result.response == expected)
        #expect(result.items.map(\.state.rawValue) == [
            "enabled", "enabled", "enabled", "enabled", "enabled", "enabled", "enabled", "disabled"
        ])
        #expect(try AuthoringBehaviorReview.evaluate(proposal.scenarios, questionnaire: questionnaire) == [true])

        // Removing the repeat declaration or the second response occurrence must invalidate the reviewed expectations.
        let collapsed = proposal.instrument.data.questionnaire.replacingOccurrences(of: #""repeats": true"#, with: #""repeats": false"#)
        try #require(collapsed != proposal.instrument.data.questionnaire)
        #expect(try AuthoringBehaviorReview.evaluate(proposal.scenarios, questionnaire: Data(collapsed.utf8)) == [false])

        var dropped = scenario
        var raw = try #require(JSONSerialization.jsonObject(with: Data(dropped.response.utf8)) as? [String: Any])
        raw["item"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(Array(response.item.prefix(1))))
        dropped.response = String(decoding: try JSONSerialization.data(withJSONObject: raw), as: UTF8.self)
        #expect(try AuthoringBehaviorReview.evaluate([dropped], questionnaire: questionnaire) == [false])
    }

    @Test
    func repeatingSourceIsRetainedInReviewWithoutAdmittingUnsupportedDraft() async throws {
        let source = try Data(contentsOf: Self.fixtures.appending(path: "repeating-medications.txt"))
        let passages = try Self.passages("repeating-medications")
        let proposal = try Self.repeatingProposal()
        let extractor = AuthoringExtractor { bytes, format in
            #expect(bytes == source)
            #expect(format == .text)
            return .synthetic(passages)
        }
        try await TestApp.withApp(
            validator: QuestionnaireWorkerReply.validator(), grantorAuthority: Self.liveAuthority, authoringExtractor: extractor
        ) { app, _ in
            let study = try await Self.study(in: app)
            let studyID = try study.requireId()
            let componentID = try proposal.componentId.requireId()
            let component = Component(studyId: studyID, data: .questionnaire(.init(questionnaire: "{}")), name: "Original", id: componentID)
            try await component.create(on: app.db)
            let service = app.grove[StudyService.self]
            try await AuthContext.$current.withValue(Self.researcher("owner")) {
                let job = try await service.createAuthoringJob(
                    studyID: studyID,
                    revision: study.draftRevision,
                    input: .init(requestId: UUID().uuidString, format: .text, sourceBase64: source.base64EncodedString())
                )
                let jobID = try job.id.requireId()
                let extracted = try await service.extractAuthoringJob(studyID: studyID, id: jobID)
                #expect(extracted.sourceDigest == FHIRValidationClient.digest(source))
                #expect(extracted.passages == passages)
                let reviewed = try await service.createAuthoringCandidate(studyID: studyID, id: jobID, proposal: proposal)
                try await Self.verifyRepeatingReview(reviewed, proposal: proposal, study: study, in: app)
            }
        }
    }
}
