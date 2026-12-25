// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import SQLKit
import Testing
import TroveAPIServer
@testable import TroveServer
import VaporTesting


extension ParticipantTaskOutcomeTests {
    enum MalformedEvidence: CaseIterable {
        case subjectSystem, subjectValue, opens, cutoff, language, approval, artifact

        func replacing(in evidence: TaskAdmission) throws -> TaskAdmission {
            let subject = evidence.subjectIdentifier
            let instrument = evidence.instrument
            return try .init(
                instrument: .init(
                    studyID: instrument.studyID,
                    publicationID: instrument.publicationID,
                    revision: instrument.revision,
                    artifactID: self == .artifact ? UUID() : instrument.artifactID,
                    componentID: instrument.componentID,
                    baseLanguage: instrument.baseLanguage,
                    sha256: instrument.sha256
                ),
                subjectIdentifier: .init(
                    system: self == .subjectSystem ? "https://unrelated.example.test" : subject.system,
                    value: self == .subjectValue ? UUID().uuidString : subject.value
                ),
                window: .init(
                    start: self == .opens ? evidence.window.start.addingTimeInterval(-60) : evidence.window.start,
                    end: self == .cutoff ? nil : evidence.window.end
                ),
                assignmentVersion: evidence.assignmentVersion,
                consentID: evidence.consentID,
                language: self == .language ? #require(LanguageTag(rawValue: "de")) : evidence.language,
                approvalID: self == .approval ? UUID() : evidence.approvalID,
                startedAt: evidence.startedAt
            )
        }
    }

    private static func seedMalformedSession(
        _ field: MalformedEvidence, task: TaskOccurrenceStore.Item, on app: Application
    ) async throws -> Components.Schemas.TaskSession {
        let service = app.grove[ConsentService.self]
        let owner = try await service.owner(of: task.id)
        let language = try #require(LanguageTag(rawValue: "en-US"))
        let start = try TaskOccurrenceStore.microseconds(TaskClock.now())
        let original = try await service.withTask(owner) {
            try await TaskAdmission.firstConfirmation(task: task.id, store: $0, language: language, startedAt: start, now: start)
        }
        let evidence = try field.replacing(in: original)
        let sql = try #require(app.db as? any SQLDatabase)
        let id = UUID()
        let json = String(decoding: try JSONEncoder().encode(evidence), as: UTF8.self)
        try await sql.raw("INSERT INTO task_sessions (id, task_id, evidence) VALUES (\(bind: id), \(bind: task.id), \(bind: json))").run()
        return .init(
            id: id.uuidString.lowercased(),
            taskId: task.id,
            consentId: evidence.consentID.uuidString.lowercased(),
            language: evidence.language,
            startedAt: start,
            performanceWindow: evidence.window,
            subjectIdentifier: evidence.subjectIdentifier
        )
    }

    @Test(arguments: MalformedEvidence.allCases)
    func changedSessionEvidenceCannotAdmitNewOutcomes(field: MalformedEvidence) async throws {
        try await PublicationWorkflowFixtures.withApp(validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let assignment = try await TaskCompletionFixture.assign(app: app, researcher: researcher, sameDay: true)
            let task = assignment.task
            let cutoff = try #require(task.cutoffAt)
            try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                let service = app.grove[ConsentService.self]
                let session = try await Self.seedMalformedSession(field, task: task, on: app)
                let id = try session.id.requireId()
                // An unbounded forged window would admit a newly authored outcome after the original cutoff.
                let attemptedAt = field == .cutoff ? cutoff.addingTimeInterval(60) : session.startedAt
                let bytes = try TaskCompletionFixture.response(for: session, authored: StudyPointExport.timestamp(attemptedAt))
                await TaskClock.$source.withValue({ cutoff.addingTimeInterval(120) }) {
                    await #expect {
                        try await TaskCompletionFixture.complete(task.id, session: session, bytes: bytes, on: app)
                    } throws: { ($0 as? ServerError)?.detail == "The session evidence changed" }
                    await #expect {
                        try await service.failTask(task: task.id, session: id, command: UUID(), failedAt: attemptedAt)
                    } throws: { ($0 as? ServerError)?.detail == "The session evidence changed" }
                }
                #expect(try await TaskCompletionFixture.count("task_completions", on: app) == 0)
                #expect(try await TaskCompletionFixture.count("task_failures", on: app) == 0)
                let sql = try #require(app.db as? any SQLDatabase)
                let staged = try await sql.raw("SELECT id FROM stored_artifacts WHERE purpose = 'taskResponse'").first()
                #expect(staged == nil)
                let audits = try await sql.raw("""
                    SELECT id FROM audit_events WHERE action IN ('task.completion.accepted', 'task.failed', 'task.receipt.disclosure')
                    """)
                    .all()
                #expect(audits.isEmpty)
            }
        }
    }
}
