// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit
import Testing
import TroveAPIServer
import TroveAPITypes
@testable import TroveServer
import Vapor
import VaporTesting


struct StudyParticipantTaskStatusTests {
    private typealias Fixture = TaskCompletionFixture

    private static func taskStatus(
        studyID: UUID, on app: Application, expectedState: Components.Schemas.StudyParticipantStatus.StatePayload = .active
    ) async throws -> Components.Schemas.StudyParticipantTaskStatus {
        try await AuthContext.$current.withValue(StudyParticipantStatusTests.reader) {
            let page = try await app.grove[StudyService.self].participantStatusPage(studyID: studyID, after: nil, limit: 1)
            let item = try #require(page.items.first)
            #expect(item.state == expectedState)
            let tasks = try #require(item.tasks)
            #expect(tasks.computedThrough <= page.computedAt)
            let unresolved = tasks.completedDue + tasks.missed + tasks.open
            #expect(tasks.due >= unresolved && tasks.due <= unresolved + tasks.failed)
            #expect(tasks.completed == tasks.completedOnTime + tasks.completedLate)
            return tasks
        }
    }

    private static func closeTasks(enrollmentID: UUID, studyID: UUID, at end: Date, on app: Application) async throws -> Int64 {
        try await app.db.transaction { transaction in
            let enrollment = try await ConsentRepository(database: transaction).lockEnrollment(id: enrollmentID, on: transaction)
            let study = try #require(try await Study.find(studyID, on: transaction))
            let store = try TaskOccurrenceStore(
                on: transaction,
                enrollment: enrollment,
                context: ClinicalEventStoreTests.participant.auditContext,
                scope: .study(studyID: studyID, groupID: study.$group.id),
                horizonDays: 60
            )
            return try await store.reconcile(now: end)
        }
    }

    /// A missed assignment stays in the denominator; a late response moves it to the numerator as a late completion.
    @Test
    func missedWorkStaysDueAndALateResponseCountsAsLate() async throws {
        try await PublicationWorkflowFixtures.withApp(validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let fixture = try await Fixture.assign(app: app, researcher: researcher)
            let lateTask = try await ParticipantTaskOutcomeTests.sameDayOccurrence(
                like: fixture.task, day: DateComponents(year: 2027, month: 6, day: 15), on: app
            )
            let cutoff = try #require(lateTask.cutoffAt)
            try await TaskClock.$now.withValue({ cutoff.addingTimeInterval(30) }) {
                let before = try await Self.taskStatus(studyID: fixture.study, on: app)
                #expect(before.due > 0 && before.missed == 1 && before.completed == 0 && before.completedDue == 0)
                #expect(before.computedThrough == cutoff.addingTimeInterval(30))
                try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                    let session = try await app.grove[ConsentService.self].startTaskSession(
                        task: lateTask.id,
                        tag: "\"\(lateTask.version)\"",
                        session: UUID(),
                        language: try #require(LanguageTag(rawValue: "en-US")),
                        startedAt: cutoff.addingTimeInterval(-120)
                    )
                    let body = try Fixture.response(for: session, authored: StudyPointExport.timestamp(cutoff.addingTimeInterval(-60)))
                    _ = try await Fixture.complete(lateTask.id, session: session, bytes: body, on: app, command: UUID())
                }
                let after = try await Self.taskStatus(studyID: fixture.study, on: app)
                #expect(after.due == before.due && after.missed == 0 && after.watermark > before.watermark)
                #expect(after.completed == 1 && after.completedDue == 1 && after.completedLate == 1 && after.completedOnTime == 0)
            }
        }
    }

    /// A response accepted before the cutoff counts as an on-time completion in the numerator.
    @Test
    func responseBeforeTheCutoffCountsAsOnTime() async throws {
        try await PublicationWorkflowFixtures.withApp(validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let fixture = try await Fixture.assign(app: app, researcher: researcher)
            let task = try await ParticipantTaskOutcomeTests.sameDayOccurrence(
                like: fixture.task, day: DateComponents(year: 2027, month: 6, day: 15), on: app
            )
            let cutoff = try #require(task.cutoffAt)
            try await TaskClock.$now.withValue({ cutoff.addingTimeInterval(-30) }) {
                try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                    let session = try await app.grove[ConsentService.self].startTaskSession(
                        task: task.id,
                        tag: "\"\(task.version)\"",
                        session: UUID(),
                        language: try #require(LanguageTag(rawValue: "en-US")),
                        startedAt: cutoff.addingTimeInterval(-120)
                    )
                    let body = try Fixture.response(for: session, authored: StudyPointExport.timestamp(cutoff.addingTimeInterval(-60)))
                    _ = try await Fixture.complete(task.id, session: session, bytes: body, on: app, command: UUID())
                }
                let status = try await Self.taskStatus(studyID: fixture.study, on: app)
                #expect(status.completed == 1 && status.completedOnTime == 1 && status.completedLate == 0 && status.completedDue == 1)
                #expect(status.missed == 0)
            }
        }
    }

    /// Excused work leaves the denominator; missed and open work stay in it.
    @Test
    func excusedWorkLeavesTheDenominatorWhileMissedWorkStays() async throws {
        try await PublicationWorkflowFixtures.withApp(validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let fixture = try await Fixture.assign(app: app, researcher: researcher)
            let missed = try await ParticipantTaskOutcomeTests.sameDayOccurrence(
                like: fixture.task, day: DateComponents(year: 2027, month: 6, day: 15), on: app
            )
            let cutoff = try #require(missed.cutoffAt)
            try await TaskClock.$now.withValue({ cutoff.addingTimeInterval(30) }) {
                let before = try await Self.taskStatus(studyID: fixture.study, on: app)
                #expect(before.missed == 1 && before.excused == 0)
                _ = try await Fixture.editor()
                try await AuthContext.$current.withValue(StudyParticipantStatusTests.reader) {
                    _ = try await app.grove[ConsentService.self].excuseTask(studyID: fixture.study, task: missed.id, tag: "\"\(missed.version)\"")
                }
                let after = try await Self.taskStatus(studyID: fixture.study, on: app)
                #expect(after.excused == 1 && after.missed == 0 && after.due == before.due - 1 && after.completedDue == 0)
                #expect(after.watermark > before.watermark)
            }
        }
    }

    /// Closing data collection ends the stream: later work is cancelled, before and after the participant's closure.
    @Test
    func closedDataCollectionCancelsLaterWorkAndKeepsTheStatusReadable() async throws {
        try await PublicationWorkflowFixtures.withApp(validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let fixture = try await Fixture.assign(app: app, researcher: researcher)
            let before = try await Self.taskStatus(studyID: fixture.study, on: app)
            #expect(before.upcoming > 0 && before.assignedThrough != nil)
            try await StudyLifecycleFixture.closeDataCollection(fixture.study, on: app.db)
            let later = Date().addingTimeInterval(30 * 86_400)
            for reconciled in [false, true] {
                if reconciled {
                    _ = try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                        try await app.grove[ConsentService.self].taskPage(
                            enrollmentID: fixture.task.enrollmentId.requireId(), cursor: nil, limit: 100
                        )
                    }
                }
                let closed = try await TaskClock.$now.withValue({ later }) { try await Self.taskStatus(studyID: fixture.study, on: app) }
                #expect(closed.computedThrough < later && closed.upcoming == 0 && closed.missed == 0 && closed.open == 0)
                #expect(closed.due == before.due && closed.cancelled == before.cancelled + before.upcoming + before.open)
            }
        }
    }

    /// Unstarted work that fell due during a pause is cancelled, also while the pause continues and after a closure ends it.
    @Test
    func workDueDuringAPauseLeavesTheDenominator() async throws {
        try await PublicationWorkflowFixtures.withApp(validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let fixture = try await Fixture.assign(app: app, researcher: researcher)
            let later = Date().addingTimeInterval(20 * 86_400)
            let before = try await TaskClock.$now.withValue({ later }) { try await Self.taskStatus(studyID: fixture.study, on: app) }
            #expect(before.due > 0)
            try await StudyLifecycleFixture.apply(.pause, study: fixture.study, researcher: researcher, on: app)
            let paused = try await TaskClock.$now.withValue({ later }) { try await Self.taskStatus(studyID: fixture.study, on: app) }
            // Every due assignment of the fixture fell due during the pause; later work stays upcoming.
            #expect(paused.due == 0 && paused.open == 0 && paused.missed == 0 && paused.upcoming == before.upcoming)
            #expect(paused.cancelled == before.cancelled + before.due)
            // Closing data collection ends the pause without a resume; the paused work stays cancelled.
            try await StudyLifecycleFixture.apply(.closeDataCollection, study: fixture.study, researcher: researcher, on: app)
            let closed = try await TaskClock.$now.withValue({ later }) { try await Self.taskStatus(studyID: fixture.study, on: app) }
            #expect(closed.due == 0 && closed.upcoming == 0 && closed.cancelled == before.cancelled + before.due + before.upcoming)
        }
    }

    /// The enrollment end closes the stream: later work is cancelled and the watermark is the closure head.
    @Test
    func normalClosureCancelsLaterWorkAndReportsTheClosureWatermark() async throws {
        try await PublicationWorkflowFixtures.withApp(validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let assignment = try await Fixture.assign(app: app, researcher: researcher, finite: true)
            let enrollment = try assignment.task.enrollmentId.requireId()
            let end = try #require(assignment.task.cutoffAt)
            let closureHead = try await Self.closeTasks(enrollmentID: enrollment, studyID: assignment.study, at: end, on: app)
            try await TaskClock.$now.withValue({ end }) {
                let closed = try await Self.taskStatus(studyID: assignment.study, on: app, expectedState: .ended)
                #expect(closed.completed == 0 && closed.upcoming == 0 && closed.watermark == closureHead && closureHead > 0)
                #expect(closed.open == 0 && closed.due == closed.missed)
                #expect(closed.computedThrough == end)
            }
            try await StudyParticipantStatusTests.assertDisclosures(study: assignment.study, count: 1, on: app)
        }
    }
}


extension StudyParticipantTaskStatusTests {
    /// Records a pause that data collection closed without a resume.
    private static func closeDuringPause(_ pause: Range<Date>, study: UUID, on sql: any SQLDatabase) async throws {
        try await sql.raw("""
            UPDATE study_lifecycles SET version = 3, recruitment_closed_at = \(bind: pause.upperBound),
                data_collection_closed_at = \(bind: pause.upperBound)
            WHERE study_id = \(bind: study)
            """)
            .run()
        for (version, command, time) in [(2, "pause", pause.lowerBound), (3, "closeDataCollection", pause.upperBound)] {
            try await sql.raw("""
                INSERT INTO study_lifecycle_transitions (id, study_id, version, command, reason, command_id, occurred_at)
                VALUES (\(bind: UUID()), \(bind: study), \(bind: version), \(bind: command), 'Synthetic', \(bind: UUID()), \(bind: time))
                """)
                .run()
        }
    }

    /// The participant's stream removes the work with its unversioned closure stamp, not as a pause cancellation.
    private static func synchronizeClosure(_ fixture: Fixture.Assignment, at time: Date, on app: Application) async throws {
        let page = try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
            try await app.grove[ConsentService.self].taskPage(
                enrollmentID: fixture.task.enrollmentId.requireId(), cursor: fixture.checkpoint, limit: 100, now: time
            )
        }
        #expect(page.invalidated.contains(fixture.task.id))
        let sql = try #require(app.db as? any SQLDatabase)
        let removal = try #require(try await sql.raw("""
            SELECT invalidated_at, invalidated_version FROM task_occurrences WHERE id = \(bind: fixture.task.id)
            """)
            .first())
        #expect(try removal.decode(column: "invalidated_at", as: Date?.self) == time)
        #expect(try removal.decode(column: "invalidated_version", as: Int64?.self) == nil)
    }

    private static func exportedTask(_ task: String, study: UUID, at time: Date, on app: Application) async throws -> StudyProjectionJSON {
        let bearer = try await FrozenTaskExportTests.exporter()
        let path = try await FrozenTaskExportTests.capture(study, at: time, app: app)
        let export = try await FrozenTaskExportTests.execute(path, app: app, bearer: bearer)
        #expect(export.members.first { $0.bundleId == task }?.taskStatus == .cancelled)
        return try #require(FrozenStudyExportTests.task(FrozenStudyExportTests.lines(export.data), id: task).resources.first)
    }

    /// A pause still open when data collection closes ends at the closure. The status cancels work due in it, and exports
    /// of the task stream date that cancellation at the pause start, before and after the participant's stream removes the
    /// work with its closure.
    @Test
    func pauseEndedByClosingDataCollectionCancelsItsWorkInTheStatusAndTheTaskStream() async throws {
        try await PublicationWorkflowFixtures.withApp(validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let fixture = try await Fixture.assign(app: app, researcher: researcher, sameDay: true)
            let task = fixture.task
            let before = try await Self.taskStatus(studyID: fixture.study, on: app)
            let pause = task.dueAt.addingTimeInterval(-10)..<task.dueAt.addingTimeInterval(10)
            let sql = try #require(app.db as? any SQLDatabase)
            try await Self.closeDuringPause(pause, study: fixture.study, on: sql)
            #expect(try await StudyLifecycle.completedPauses(studyID: fixture.study, on: app.db) == [pause])
            let later = pause.upperBound.addingTimeInterval(1)
            for synchronized in [false, true] {
                if synchronized {
                    try await Self.synchronizeClosure(fixture, at: later, on: app)
                }
                let status = try await TaskClock.$now.withValue({ later }) { try await Self.taskStatus(studyID: fixture.study, on: app) }
                #expect(status.due == 0 && status.upcoming == 0 && status.cancelled == before.cancelled + before.upcoming + before.due)
                let exported = try await Self.exportedTask(task.id, study: fixture.study, at: later, on: app)
                #expect(exported["lastModified"]?.string == (try TroveDateTranscoder().encode(max(pause.lowerBound, task.assignedAt))))
            }
        }
    }
}
