// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import SQLKit
import Testing
import TroveAPIServer
@testable import TroveServer
import VaporTesting


extension ParticipantTaskCompletionTests {
    private typealias AdoptionFixture = TaskCompletionFixture

    private static func completeAcrossAdoption(
        _ assignment: AdoptionFixture.Assignment, storage: PublicationStorage, on app: Application
    ) async throws {
        let task = assignment.task
        let enrollment = try task.enrollmentId.requireId()
        let cutoff = try #require(task.cutoffAt)
        let acceptedAt = cutoff.addingTimeInterval(60)
        let clock = MovableClock(TaskClock.now())
        let service = app.grove[ConsentService.self]
        let before = try await AdoptionFixture.stored(task.id, on: app)
        try await TaskClock.$source.withValue({ clock.now }) {
            let session = try await AdoptionFixture.start(task, on: app)
            let authored = StudyPointExport.timestamp(session.startedAt)
            let bytes = try AdoptionFixture.response(for: session, authored: authored)
            let command = UUID()
            await storage.afterNextUpload {
                let adoption = try await ClinicalEventStoreTests.acceptConsent(enrollmentID: enrollment, on: app, revision: task.revision + 1)
                let adoptedAt = try #require(adoption.createdAt)
                try #require(session.startedAt < adoptedAt && adoptedAt < cutoff)
                let delta = try await AdoptionFixture.drain(service, enrollment: enrollment, from: assignment.checkpoint)
                #expect(delta.invalidated.contains(task.id) && !delta.items.contains { $0.id == task.id })
                #expect(!delta.items.contains { $0.scheduleId == task.scheduleId && $0.dueAt == task.dueAt })
                #expect(try await AdoptionFixture.count("task_completions", on: app) == 0)
                clock.move(to: acceptedAt)
            }
            clock.move(to: cutoff.addingTimeInterval(-60))
            let receipt = try await AdoptionFixture.complete(task.id, session: session, bytes: bytes, on: app, command: command)
            #expect(receipt.acceptedAt == acceptedAt && receipt.authored == authored)
            #expect(receipt.consentId == assignment.consent.uuidString.lowercased() && receipt.revision == task.revision)
            #expect(receipt.subjectIdentifier == session.subjectIdentifier && receipt.language == session.language)
            #expect(receipt.performanceWindow == session.performanceWindow && receipt.performanceWindow.end == cutoff)
            #expect(receipt.questionnaireSHA256 == task.sha256 && receipt.responseSHA256 == FHIRValidationClient.digest(bytes))
            #expect(try await AdoptionFixture.complete(task.id, session: session, bytes: bytes, on: app, command: command) == receipt)
            let delta = try await AdoptionFixture.drain(service, enrollment: enrollment, from: assignment.checkpoint)
            let outcome = try #require(delta.items.first { $0.id == task.id })
            #expect(outcome.state == .completed && outcome.resultReferences == [receipt.id] && !delta.invalidated.contains(task.id))
            let after = try await AdoptionFixture.stored(task.id, on: app)
            #expect(after.version == before.version && after.projection == before.projection)
            try await Self.checkAdoptedReceiptHistory(task, outcome: outcome, receipt: receipt, on: app)
            let recovered = try await service.taskReceipt(task: task.id, session: session.id.requireId(), command: command)
            #expect(recovered == .TaskCompletionReceipt(receipt))
        }
    }

    private static func checkAdoptedReceiptHistory(
        _ task: TaskOccurrenceStore.Item, outcome: TaskOccurrenceStore.Item, receipt: Components.Schemas.TaskCompletionReceipt, on app: Application
    ) async throws {
        let sql = try #require(app.db as? any SQLDatabase)
        let enrollment = try task.enrollmentId.requireId()
        let receiptID = try receipt.id.requireId()
        let history = try #require(try await sql.raw("""
            SELECT t.invalidated_version, t.invalidated_at, c.version, a.digest, a.state
            FROM task_occurrences t JOIN task_completions c ON c.task_id = t.id
            JOIN stored_artifacts a ON a.id = c.response_artifact_id
            WHERE t.id = \(bind: task.id) AND c.id = \(bind: receiptID)
            """)
            .first())
        let removal = try history.decode(column: "invalidated_version", as: Int64.self)
        let invalidatedAt = try history.decode(column: "invalidated_at", as: Date.self)
        #expect(task.version < removal && removal < outcome.version && invalidatedAt < receipt.acceptedAt)
        #expect(try history.decode(column: "version", as: Int64.self) == outcome.version)
        #expect(try history.decode(column: "digest", as: String.self) == receipt.responseSHA256)
        #expect(try history.decode(column: "state", as: String.self) == "retained")
        #expect(try await AdoptionFixture.count("task_completions", on: app) == 1)
        let invalidation = "\(removal)/\(task.id)"
        let completion = "\(outcome.version)/\(task.id)"
        let audits = try await sql.raw("""
            SELECT action FROM audit_events
            WHERE (target_id = \(bind: enrollment) AND target_version = \(bind: invalidation))
                OR (target_id = \(bind: receiptID) AND (target_version = \(bind: completion) OR action = 'task.receipt.disclosure'))
            ORDER BY action
            """)
            .all()
        #expect(try audits.map { try $0.decode(column: "action", as: String.self) } == [
            "task.completion.accepted", "task.receipt.disclosure", "task.receipt.disclosure", "tasks.invalidated"
        ])
    }

    @Test
    func adoptionWhileStagingStillAdmitsTheEarlierSessionAfterItsCutoff() async throws {
        let storage = PublicationStorage()
        try await PublicationWorkflowFixtures.withApp(storageProvider: storage, validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let assignment = try await AdoptionFixture.assign(app: app, researcher: researcher, finite: true, sameDay: true)
            try await AdoptionFixture.publish(studyID: assignment.study, app: app, researcher: researcher)
            try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                try await Self.completeAcrossAdoption(assignment, storage: storage, on: app)
            }
        }
    }
}
