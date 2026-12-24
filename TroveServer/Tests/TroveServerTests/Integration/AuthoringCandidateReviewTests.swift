// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit
import Testing
import TroveAPIServer
@testable import TroveServer
import VaporTesting


extension AuthoringJobTests {
    enum UnicodeProposalField: CaseIterable, Sendable {
        case scenarioName
        case unresolved
    }

    static let fixtures = MultilingualQuestionnaireFixture.directory.deletingLastPathComponent().appending(path: "Authoring")

    /// The restricted worker's extraction of `<name>.docx`. The worker tests compare these files with its real output.
    static func passages(_ name: String = "weekly") throws -> [Components.Schemas.AuthoringPassage] {
        try JSONDecoder().decode([Components.Schemas.AuthoringPassage].self, from: Data(contentsOf: fixtures.appending(path: "\(name).passages.json")))
    }

    static func weeklyProposal() throws -> Components.Schemas.AuthoringCandidateInput {
        try JSONDecoder().decode(Components.Schemas.AuthoringCandidateInput.self, from: Data(contentsOf: fixtures.appending(path: "weekly.json")))
    }

    static func checkConcurrentApply(_ apply: @escaping @Sendable () async throws -> Void) async throws {
        let successes = try await withThrowingTaskGroup(of: Bool.self) { group in
            for _ in 0..<2 {
                group.addTask {
                    do {
                        try await apply()
                        return true
                    } catch let failure as ServerError where failure.status == .preconditionFailed {
                        return false
                    }
                }
            }
            var successes = 0
            for try await applied in group where applied { successes += 1 }
            return successes
        }
        #expect(successes == 1)
    }

    static func verifyExpiry(jobID: UUID, study: Study, candidate: Components.Schemas.AuthoringCandidate, app: Application) async throws {
        let job = try #require(try await AuthoringJobRecord.find(jobID, on: app.db))
        let service = app.grove[StudyService.self]
        func update(for stored: Data) throws -> ReviewedAuthoringUpdate {
            try .init(
                jobID: jobID,
                sha256: FHIRValidationClient.digest(stored),
                componentID: candidate.proposal.componentId.requireId(),
                instrument: candidate.proposal.instrument
            )
        }
        for duringEdit in [false, true] {
            var timed = candidate
            let deadline = Date().addingTimeInterval(duringEdit ? 2 : -1)
            timed.expiresAt = deadline
            job.candidate = try JSONEncoder().encode(timed)
            try await job.update(on: app.db)
            let review = try update(for: #require(job.candidate))
            await confirmation(expectedCount: duringEdit ? 1 : 0) { edited in
                await #expect(throws: ServerError.self) {
                    try await service.editDraft(id: study.requireId(), expectedRevision: study.draftRevision, candidate: review) { _, _ in
                        edited()
                        try await Task.sleep(for: .seconds(max(0, deadline.timeIntervalSinceNow) + 0.02))
                    }
                }
            }
            #expect(try await Study.find(study.requireId(), on: app.db)?.draftRevision == study.draftRevision)
            #expect(try await AuthoringJobRecord.find(jobID, on: app.db)?.appliedRevision == nil)
        }
        for incomplete in [false, true] {
            var mismatched = candidate
            if incomplete {
                mismatched.evidence.removeLast()
            } else {
                mismatched.evidence[0].responseDigest = String(repeating: "0", count: 64)
            }
            job.candidate = try JSONEncoder().encode(mismatched)
            try await job.update(on: app.db)
            let review = try update(for: #require(job.candidate))
            await #expect(throws: ServerError.self) {
                try await service.editDraft(id: study.requireId(), expectedRevision: study.draftRevision, candidate: review) { _, _ in
                    Issue.record("Mismatched paired evidence admitted a draft write")
                }
            }
        }
        var expired = candidate
        expired.expiresAt = .distantPast
        job.candidate = try JSONEncoder().encode(expired)
        try await job.update(on: app.db)
        let renewed = try await service.createAuthoringCandidate(studyID: study.requireId(), id: jobID, proposal: candidate.proposal)
        #expect(try #require(renewed.candidate).expiresAt > Date())
    }

    static func verifyBlockedScenario(study: Study, proposal: Components.Schemas.AuthoringCandidateInput, app: Application) async throws {
        let service = app.grove[StudyService.self]
        let studyID = try study.requireId()
        let job = try await service.createAuthoringJob(
            studyID: studyID, revision: study.draftRevision, input: .init(requestId: UUID().uuidString, format: .text, sourceBase64: "eA==")
        )
        let id = try job.id.requireId()
        _ = try await service.extractAuthoringJob(studyID: studyID, id: id)
        var changed = proposal
        changed.scenarios[0].expected[1].state = .enabled
        let result = try await service.createAuthoringCandidate(studyID: studyID, id: id, proposal: changed)
        #expect(result.candidate?.evidence.first?.status == .valid)
        #expect(result.candidate?.evidence.first?.behaviorMatched == false)
        #expect(result.candidate?.evidence.first?.diagnostics.contains { $0.rule == "authoring-behavior" } == true)
        let reviewSHA256 = try #require(result.reviewSHA256)
        await #expect(throws: ServerError.self) {
            try await app.grove[ComponentService.self].replaceQuestionnaire(
                studyID: studyID,
                id: proposal.componentId.requireId(),
                expectedRevision: study.draftRevision,
                name: proposal.instrument.name,
                content: proposal.instrument.data,
                administrationLanguages: proposal.instrument.administrationLanguages,
                authoringReview: (id, reviewSHA256)
            )
        }
        _ = try await service.readAuthoringJob(studyID: studyID, id: id, cancel: true)
    }

    static func verifyQuota(study: Study, appliedID: UUID, service: StudyService, app: Application) async throws {
        let id = try study.requireId()
        var jobs: [UUID] = []
        // The applied source still occupies a slot after its work deadline and draft revision have passed.
        let applied = try #require(try await AuthoringJobRecord.find(appliedID, on: app.db))
        applied.workUntil = .distantPast
        try await applied.update(on: app.db)
        for _ in 0..<63 {
            let job = try await service.createAuthoringJob(
                studyID: id, revision: study.draftRevision, input: .init(requestId: UUID().uuidString, format: .text, sourceBase64: "eA==")
            )
            jobs.append(try job.id.requireId())
        }
        let unsupported = try #require(try await AuthoringJobRecord.find(jobs.last, on: app.db))
        unsupported.status = .unsupported
        try await unsupported.update(on: app.db)
        await #expect(throws: ServerError.self) {
            try await service.createAuthoringJob(
                studyID: id, revision: study.draftRevision, input: .init(requestId: UUID().uuidString, format: .text, sourceBase64: "eA==")
            )
        }
        let expired = try #require(try await AuthoringJobRecord.find(jobs.first, on: app.db))
        expired.workUntil = .distantPast
        try await expired.update(on: app.db)
        let expiredID = try expired.requireId()
        let next = Components.Schemas.AuthoringSourceInput(requestId: UUID().uuidString, format: .text, sourceBase64: "eA==")
        await #expect(throws: ServerError.self) {
            try await service.createAuthoringJob(studyID: id, revision: study.draftRevision, input: next)
        }
        await #expect(throws: ServerError.self) { try await service.extractAuthoringJob(studyID: id, id: expiredID) }
        #expect(try await AuthoringJobRecord.find(expiredID, on: app.db)?.source == Data("x".utf8))
        #expect(try await StudyService.eraseExpiredAuthoringSources(on: app.db) == 1)
        let erased = try #require(try await AuthoringJobRecord.find(expiredID, on: app.db))
        #expect(erased.status == .expired && erased.source == nil && erased.passages == nil && erased.candidate == nil)
        _ = try await service.createAuthoringJob(studyID: id, revision: study.draftRevision, input: next)
        await #expect(throws: ServerError.self) {
            try await service.createAuthoringJob(
                studyID: id, revision: study.draftRevision, input: .init(requestId: UUID().uuidString, format: .text, sourceBase64: "eA==")
            )
        }
        #expect(try await StudyService.eraseExpiredAuthoringSources(on: app.db) == 0)
        #expect(try await AuthoringJobRecord.find(appliedID, on: app.db)?.source != nil)
        await #expect(throws: ServerError.self) { try await service.extractAuthoringJob(studyID: id, id: expiredID) }
    }

    static func checkApplyAudit(id: UUID, revision: UUID, in app: Application) async throws {
        let sql = try #require(app.db as? any SQLDatabase)
        let receipts = try await sql.raw("""
            SELECT target_version FROM audit_events WHERE action = 'authoring.job.applied' AND target_id = \(bind: id)
            """)
            .all()
        #expect(receipts.count == 1)
        #expect(try receipts.first?.decode(column: "target_version", as: String.self) == revision.uuidString)
    }

    private static func verifyUnicodeRetry(
        _ proposal: Components.Schemas.AuthoringCandidateInput, field: UnicodeProposalField, jobID: UUID, study: Study, in app: Application
    ) async throws {
        let service = app.grove[StudyService.self]
        let studyID = try study.requireId()
        let original = try await service.createAuthoringCandidate(studyID: studyID, id: jobID, proposal: proposal)
        let originalBytes = try #require(try await AuthoringJobRecord.find(jobID, on: app.db)?.candidate)
        let originalDigest = FHIRValidationClient.digest(originalBytes)
        #expect(original.reviewSHA256 == originalDigest)
        #expect(original.candidate?.validation == .valid)
        #expect(original.candidate?.evidence.map(\.status) == [.valid, .valid])

        let retry = try await service.createAuthoringCandidate(studyID: studyID, id: jobID, proposal: proposal)
        #expect(retry == original)
        #expect(try await AuthoringJobRecord.find(jobID, on: app.db)?.candidate == originalBytes)

        var changed = proposal
        let decomposed = "Cafe\u{0301}"
        switch field {
        case .scenarioName: changed.scenarios[0].name = decomposed
        case .unresolved: changed.unresolved[0] = decomposed
        }
        #expect(changed == proposal) // Swift String equality treats the two Unicode representations as equivalent.
        let replacement = try await service.createAuthoringCandidate(studyID: studyID, id: jobID, proposal: changed)
        let reviewed = try #require(replacement.candidate)
        let value = field == .scenarioName ? reviewed.proposal.scenarios[0].name : reviewed.proposal.unresolved[0]
        #expect(Data(value.utf8) == Data(decomposed.utf8))
        #expect(reviewed.evidence == original.candidate?.evidence)
        let replacementBytes = try #require(try await AuthoringJobRecord.find(jobID, on: app.db)?.candidate)
        let replacementDigest = FHIRValidationClient.digest(replacementBytes)
        #expect(replacement.reviewSHA256 == replacementDigest)
        #expect(replacementDigest != originalDigest)
        #expect(try await service.readAuthoringJob(studyID: studyID, id: jobID, cancel: false) == replacement)

        let sql = try #require(app.db as? any SQLDatabase)
        let rows = try await sql.raw("""
            SELECT target_version FROM audit_events WHERE action = 'authoring.job.disclosure' AND target_id = \(bind: jobID)
            """)
            .all()
        let versions = try rows.map { try $0.decode(column: "target_version", as: String.self) }
        let base = study.draftRevision.uuidString
        let first = "\(base)/\(originalDigest)"
        let second = "\(base)/\(replacementDigest)"
        #expect(versions.sorted() == [base, first, first, second, second].sorted())
    }

    /// The review names what the source left open; it applies only once a review without open questions replaces it.
    private static func verifyUnresolved(
        _ proposal: Components.Schemas.AuthoringCandidateInput, jobID: UUID, study: Study, in app: Application
    ) async throws {
        let service = app.grove[StudyService.self]
        let studyID = try study.requireId()
        var open = proposal
        open.unresolved = ["The source does not name the recall period."]
        let reviewed = try await service.createAuthoringCandidate(studyID: studyID, id: jobID, proposal: open)
        let candidate = try #require(reviewed.candidate)
        // Without the open question, this review would pass every other apply check.
        let failing = candidate.evidence.filter { $0.status != .valid || !$0.behaviorMatched }
        try #require(candidate.validation == .valid && failing.isEmpty)
        func update(_ sha256: String?) throws -> ReviewedAuthoringUpdate {
            try .init(
                jobID: jobID, sha256: #require(sha256), componentID: proposal.componentId.requireId(), instrument: proposal.instrument
            )
        }
        let refused = try update(reviewed.reviewSHA256)
        do {
            try await service.editDraft(id: studyID, expectedRevision: study.draftRevision, candidate: refused) { _, _ in
                Issue.record("A review with an open question reached the draft write")
            }
            Issue.record("A review with an open question was applied")
        } catch let error as ServerError {
            #expect(error.status == .conflict)
        }
        #expect(try await Study.find(studyID, on: app.db)?.draftRevision == study.draftRevision)
        #expect(try await AuthoringJobRecord.find(jobID, on: app.db)?.appliedRevision == nil)

        let resolved = try await service.createAuthoringCandidate(studyID: studyID, id: jobID, proposal: proposal)
        let accepted = try update(resolved.reviewSHA256)
        try await service.editDraft(id: studyID, expectedRevision: study.draftRevision, candidate: accepted) { _, _ in }
        #expect(try await AuthoringJobRecord.find(jobID, on: app.db)?.appliedRevision != nil)
    }

    private static func verifyEarlierEvaluator(
        _ proposal: Components.Schemas.AuthoringCandidateInput, jobID: UUID, study: Study, in app: Application
    ) async throws {
        let service = app.grove[StudyService.self]
        let studyID = try study.requireId()
        var earlier = try #require(try await service.createAuthoringCandidate(studyID: studyID, id: jobID, proposal: proposal).candidate)
        // Without the earlier evaluator, this review would pass every other apply check.
        try #require(earlier.validation == .valid && earlier.proposal.unresolved.isEmpty)
        try #require(earlier.evidence.allSatisfy { $0.status == .valid && $0.behaviorMatched })
        earlier.evaluator = "trove-questionnaire-scenarios-1"
        let earlierBytes = try JSONEncoder().encode(earlier)
        let record = try #require(try await AuthoringJobRecord.find(jobID, on: app.db))
        record.candidate = earlierBytes
        try await record.update(on: app.db)
        let update = try ReviewedAuthoringUpdate(
            jobID: jobID,
            sha256: FHIRValidationClient.digest(earlierBytes),
            componentID: proposal.componentId.requireId(),
            instrument: proposal.instrument
        )
        do {
            try await service.editDraft(id: studyID, expectedRevision: study.draftRevision, candidate: update) { _, _ in
                Issue.record("A review from an earlier scenario evaluator reached the draft write")
            }
            Issue.record("A review from an earlier scenario evaluator was applied")
        } catch let error as ServerError {
            #expect(error.status == .conflict)
        }
        #expect(try await Study.find(studyID, on: app.db)?.draftRevision == study.draftRevision)
        #expect(try await AuthoringJobRecord.find(jobID, on: app.db)?.appliedRevision == nil)

        // The same proposal is reviewed again instead of reusing the stored review.
        let renewed = try await service.createAuthoringCandidate(studyID: studyID, id: jobID, proposal: proposal)
        #expect(renewed.candidate?.evaluator == QuestionnaireScenarios.evaluator)
        #expect(renewed.reviewSHA256 != update.sha256)
        // The renewed review applies, so the earlier evaluator was the only reason to refuse the first one.
        let reviewed = try ReviewedAuthoringUpdate(
            jobID: jobID,
            sha256: #require(renewed.reviewSHA256),
            componentID: proposal.componentId.requireId(),
            instrument: proposal.instrument
        )
        try await service.editDraft(id: studyID, expectedRevision: study.draftRevision, candidate: reviewed) { _, _ in }
        let applied = try #require(try await Study.find(studyID, on: app.db)?.draftRevision)
        #expect(applied != study.draftRevision)
        #expect(try await AuthoringJobRecord.find(jobID, on: app.db)?.appliedRevision == applied)
    }

    @Test(arguments: UnicodeProposalField.allCases)
    func candidateRetryUsesExactUnicodeAndAuditsTheDisclosedReview(field: UnicodeProposalField) async throws {
        let extractor = AuthoringExtractor { _, _ in .synthetic(try Self.passages()) }
        try await TestApp.withApp(
            validator: QuestionnaireWorkerReply.validator(), grantorAuthority: Self.liveAuthority, authoringExtractor: extractor
        ) { app, _ in
            let study = try await Self.study(in: app)
            let studyID = try study.requireId()
            var composed = try Self.weeklyProposal()
            composed.scenarios[0].name = "Caf\u{00E9}"
            composed.unresolved = ["Caf\u{00E9}"]
            let proposal = composed
            let component = Component(
                studyId: studyID, data: .questionnaire(.init(questionnaire: "{}")), name: "Original", id: try proposal.componentId.requireId()
            )
            try await component.create(on: app.db)
            let service = app.grove[StudyService.self]
            try await AuthContext.$current.withValue(Self.researcher("owner")) {
                let job = try await service.createAuthoringJob(
                    studyID: studyID, revision: study.draftRevision, input: .init(requestId: UUID().uuidString, format: .text, sourceBase64: "eA==")
                )
                let id = try job.id.requireId()
                _ = try await service.extractAuthoringJob(studyID: studyID, id: id)
                try await Self.verifyUnicodeRetry(proposal, field: field, jobID: id, study: study, in: app)
            }
        }
    }

    @Test
    func reviewFromAnEarlierScenarioEvaluatorRequiresANewReview() async throws {
        let extractor = AuthoringExtractor { _, _ in .synthetic(try Self.passages()) }
        try await TestApp.withApp(
            validator: QuestionnaireWorkerReply.validator(), grantorAuthority: Self.liveAuthority, authoringExtractor: extractor
        ) { app, _ in
            let study = try await Self.study(in: app)
            let studyID = try study.requireId()
            let proposal = try Self.weeklyProposal()
            let component = Component(
                studyId: studyID, data: .questionnaire(.init(questionnaire: "{}")), name: "Original", id: try proposal.componentId.requireId()
            )
            try await component.create(on: app.db)
            let service = app.grove[StudyService.self]
            try await AuthContext.$current.withValue(Self.researcher("owner")) {
                let job = try await service.createAuthoringJob(
                    studyID: studyID, revision: study.draftRevision, input: .init(requestId: UUID().uuidString, format: .text, sourceBase64: "eA==")
                )
                let id = try job.id.requireId()
                _ = try await service.extractAuthoringJob(studyID: studyID, id: id)
                try await Self.verifyEarlierEvaluator(proposal, jobID: id, study: study, in: app)
            }
        }
    }

    @Test
    func reviewWithAnOpenQuestionCannotBeApplied() async throws {
        let extractor = AuthoringExtractor { _, _ in .synthetic(try Self.passages()) }
        try await TestApp.withApp(
            validator: QuestionnaireWorkerReply.validator(), grantorAuthority: Self.liveAuthority, authoringExtractor: extractor
        ) { app, _ in
            let study = try await Self.study(in: app)
            let studyID = try study.requireId()
            let proposal = try Self.weeklyProposal()
            let component = Component(
                studyId: studyID, data: .questionnaire(.init(questionnaire: "{}")), name: "Original", id: try proposal.componentId.requireId()
            )
            try await component.create(on: app.db)
            let service = app.grove[StudyService.self]
            try await AuthContext.$current.withValue(Self.researcher("owner")) {
                let job = try await service.createAuthoringJob(
                    studyID: studyID, revision: study.draftRevision, input: .init(requestId: UUID().uuidString, format: .text, sourceBase64: "eA==")
                )
                let id = try job.id.requireId()
                _ = try await service.extractAuthoringJob(studyID: studyID, id: id)
                try await Self.verifyUnresolved(proposal, jobID: id, study: study, in: app)
            }
        }
    }

    @Test
    func citationsRequireTheExactSourceWordingInEveryLanguage() throws {
        let proposal = try Self.weeklyProposal()
        let passages = try Self.passages()
        try AuthoringCitations.check(proposal, passages: passages)
        func rejects(_ change: (inout Components.Schemas.AuthoringCandidateInput) throws -> Void) throws {
            var changed = proposal
            try change(&changed)
            #expect(throws: ServerError.self) { try AuthoringCitations.check(changed, passages: passages) }
        }
        func replacing(_ old: String, with new: String) -> (inout Components.Schemas.AuthoringCandidateInput) -> Void {
            { $0.instrument.data = .init(questionnaire: $0.instrument.data.questionnaire.replacingOccurrences(of: old, with: new)) }
        }
        // A missing language, an excerpt absent from its passage and an uncited answer option.
        try rejects { $0.citations.removeAll { $0.language == "de" } }
        try rejects { $0.citations[0].quote = "Absent from the source" }
        try rejects { $0.citations[0].location = "word/document.xml#p3" }
        try rejects { $0.citations.removeAll { $0.option == "tea" && $0.language == "de" } }
        // Paraphrased wording cannot be cited, even when the citation still names the source excerpt.
        try rejects(replacing("What did you drink?", with: "What did you have?"))
        try rejects(replacing("\"valueString\": \"Kaffee\"", with: "\"valueString\": \"Café\""))
        // A wording without one of the questionnaire's languages does not fall back.
        try rejects { proposal in
            let bytes = Data(proposal.instrument.data.questionnaire.utf8)
            var resource = try #require(try JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            var items = try #require(resource["item"] as? [[String: Any]])
            var options = try #require(items[1]["answerOption"] as? [[String: Any]])
            var coding = try #require(options[1]["valueCoding"] as? [String: Any])
            coding.removeValue(forKey: "_display")
            options[1]["valueCoding"] = coding
            items[1]["answerOption"] = options
            resource["item"] = items
            proposal.instrument.data = .init(questionnaire: String(decoding: try JSONSerialization.data(withJSONObject: resource), as: UTF8.self))
        }
    }

    @Test
    func differingExpectedBranchesFailDespiteUnchangedResponses() throws {
        let bytes = try Data(contentsOf: Self.fixtures.appending(path: "weekly.json"))
        var proposal = try JSONDecoder().decode(Components.Schemas.AuthoringCandidateInput.self, from: bytes)
        let questionnaire = Data(proposal.instrument.data.questionnaire.utf8)
        #expect(try AuthoringBehaviorReview.evaluate(proposal.scenarios, questionnaire: questionnaire) == [true, true])
        proposal.scenarios[0].expected[1].state = .enabled
        #expect(try AuthoringBehaviorReview.evaluate(proposal.scenarios, questionnaire: questionnaire) == [false, true])
        proposal.scenarios[1].expected.removeLast()
        #expect(try AuthoringBehaviorReview.evaluate(proposal.scenarios, questionnaire: questionnaire) == [false, false])
    }
}
