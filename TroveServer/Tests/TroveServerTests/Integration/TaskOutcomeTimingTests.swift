// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import HTTPTypes
import SQLKit
import Testing
import TroveAPIServer
import TroveAPITypes
import VaporTesting


@testable import TroveServer


struct TaskOutcomeTimingTests {
    private typealias Fixture = TaskCompletionFixture
    private typealias Receipt = Components.Schemas.TaskOutcomeReceipt

    private static func submission(
        _ session: Components.Schemas.TaskSession, recorded: Date, failure: Bool, on app: Application
    ) throws -> @Sendable () async throws -> Receipt {
        let id = try session.id.requireId()
        let command = UUID()
        let bytes = try Fixture.response(for: session, authored: TroveDateTranscoder().encode(recorded))
        return {
            if failure {
                return try await .TaskFailureReceipt(app.grove[ConsentService.self].failTask(
                    task: session.taskId, session: id, command: command, failedAt: recorded
                ))
            }
            return try await .TaskCompletionReceipt(Fixture.complete(session.taskId, session: session, bytes: bytes, on: app, command: command))
        }
    }

    private static func confirm(
        _ task: TaskOccurrenceStore.Item, startedAt: Date, on app: Application
    ) async throws -> Components.Schemas.TaskSession {
        try await app.grove[ConsentService.self].startTaskSession(
            task: task.id, tag: "\"\(task.version)\"", session: UUID(), language: #require(LanguageTag(rawValue: "en-US")), startedAt: startedAt
        )
    }

    private static func expectRefusal<Value: Sendable>(
        _ submit: @Sendable () async throws -> Value, at now: Date, detail: String, status: HTTPResponse.Status = .conflict
    ) async {
        await TaskClock.$source.withValue({ now }) {
            await #expect { try await submit() } throws: {
                ($0 as? ServerError)?.status == status && ($0 as? ServerError)?.detail == detail
            }
        }
    }

    private static func recordCompletedPause(study: UUID, start: Date, end: Date, on app: Application) async throws {
        let sql = try #require(app.db as? any SQLDatabase)
        try await sql.raw("UPDATE study_lifecycles SET version = 3 WHERE study_id = \(bind: study)").run()
        for (version, command, instant) in [(Int64(2), "pause", start), (Int64(3), "resume", end)] {
            try await sql.raw("""
                INSERT INTO study_lifecycle_transitions (id, study_id, version, command, reason, command_id, occurred_at)
                VALUES (\(bind: UUID()), \(bind: study), \(bind: version), \(bind: command), 'Synthetic', \(bind: UUID()), \(bind: instant))
                """)
                .run()
        }
    }

    private static func expectClosedStudyReplay(
        _ accepted: Receipt, submit: @Sendable () async throws -> Receipt, assignment: Fixture.Assignment, researcher: String?, on app: Application
    ) async throws {
        let service = app.grove[ConsentService.self]
        try await StudyLifecycleFixture.apply(.closeDataCollection, study: assignment.study, researcher: researcher, on: app)
        let enrollment = try assignment.task.enrollmentId.requireId()
        _ = try await service.taskPage(enrollmentID: enrollment, cursor: nil, limit: 100)
        let sql = try #require(app.db as? any SQLDatabase)
        let row = try #require(try await sql.raw("SELECT task_closure_base FROM enrollments WHERE id = \(bind: enrollment)").first())
        #expect(try row.decode(column: "task_closure_base", as: Int64?.self) != nil)
        #expect(try await submit() == accepted)
        _ = try await ParticipantFixtures.createParticipant(on: app.db, identityProviderId: "other-outcome-owner")
        await AuthContext.$current.withValue(StudyLifecycleFixture.participant("other-outcome-owner")) {
            #expect(await Fixture.refuses(.notFound) { try await submit() })
        }
    }

    @Test(arguments: [false, true])
    func futureStartAndOutcomeWaitAndExactReceiptReplays(failure: Bool) async throws {
        try await PublicationWorkflowFixtures.withApp(validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let assignment = try await Fixture.assign(app: app, researcher: researcher, finite: true)
            let task = assignment.task
            let now = TaskClock.now().addingTimeInterval(5).flooredToSecond
            let start = now.addingTimeInterval(2)
            let outcome = now.addingTimeInterval(300)
            let table = failure ? "task_failures" : "task_completions"
            try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                let early: @Sendable () async throws -> Components.Schemas.TaskSession = {
                    try await Self.confirm(task, startedAt: start, on: app)
                }
                await Self.expectRefusal(early, at: now, detail: "Retry when the recorded session start has passed")
                #expect(try await Fixture.count("task_sessions", on: app) == 0)
                let session = try await TaskClock.$source.withValue({ start }) { try await Self.confirm(task, startedAt: start, on: app) }
                let submit = try Self.submission(session, recorded: outcome, failure: failure, on: app)
                let tooFar = try Self.submission(session, recorded: outcome.addingTimeInterval(1), failure: failure, on: app)
                let hardRefusal = failure ? TaskResultEvidence.deviceTimeBeyondCeiling : TaskResultEvidence.invalidOutput
                await Self.expectRefusal(tooFar, at: now, detail: hardRefusal.detail, status: hardRefusal.status)
                await Self.expectRefusal(submit, at: now, detail: "Retry when the recorded session start has passed")
                await Self.expectRefusal(submit, at: start, detail: TaskResultEvidence.futureOutcome.detail)
                #expect(try await Fixture.count(table, on: app) == 0)
                #expect(try await Fixture.stored(task.id, on: app).version == task.version)

                let accepted = try await TaskClock.$source.withValue({ outcome }) { try await submit() }
                try await StudyLifecycleFixture.apply(.pause, study: assignment.study, researcher: researcher, on: app)
                let replay = try await TaskClock.$source.withValue({ now.addingTimeInterval(-2) }) { try await submit() }
                #expect(replay == accepted)

                try await Self.expectClosedStudyReplay(accepted, submit: submit, assignment: assignment, researcher: researcher, on: app)
                #expect(await Fixture.refuses(.conflict) { try await tooFar() })
                #expect(try await Fixture.count(table, on: app) == 1)
                _ = try await app.grove[ParticipantEnrollmentService.self].withdraw(enrollmentId: task.enrollmentId.requireId())
                #expect(await Fixture.refuses(.conflict) { try await submit() })
            }
        }
    }

    @Test(arguments: [false, true], [-1, 0, 2])
    func retryAfterResumeUsesTheRecordedOutcomeTime(failure: Bool, secondsFromPause: Int) async throws {
        try await PublicationWorkflowFixtures.withApp(validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let assignment = try await Fixture.assign(app: app, researcher: researcher)
            let task = assignment.task
            try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                let session = try await Fixture.start(task, on: app)
                let pause = session.startedAt.flooredToSecond.addingTimeInterval(3.000002)
                let resume = pause.addingTimeInterval(2)
                let recorded = pause.addingTimeInterval(TimeInterval(secondsFromPause))
                let before = pause.addingTimeInterval(-1.5)
                let after = resume.addingTimeInterval(1)
                let submit = try Self.submission(session, recorded: recorded, failure: failure, on: app)
                let table = failure ? "task_failures" : "task_completions"
                await Self.expectRefusal(submit, at: before, detail: TaskResultEvidence.futureOutcome.detail)

                try await Self.recordCompletedPause(study: assignment.study, start: pause, end: resume, on: app)
                if secondsFromPause == 0 {
                    let detail = failure
                        ? "The task failure occurred while the study was paused" : "The task response was authored while the study was paused"
                    await Self.expectRefusal(submit, at: before, detail: TaskResultEvidence.futureOutcome.detail)
                    await Self.expectRefusal(submit, at: after, detail: detail)
                    #expect(try await Fixture.count(table, on: app) == 0)
                    #expect(try await Fixture.stored(task.id, on: app).version == task.version)
                } else {
                    _ = try await TaskClock.$source.withValue({ after }) { try await submit() }
                    #expect(try await Fixture.count(table, on: app) == 1)
                }
            }
        }
    }

    @Test
    func offlineSessionStartsAtResumeButNotAtPause() async throws {
        try await PublicationWorkflowFixtures.withApp(validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let assignment = try await Fixture.assign(app: app, researcher: researcher)
            let task = assignment.task
            let service = app.grove[ConsentService.self]
            let language = try #require(LanguageTag(rawValue: "en-US"))
            let tag = "\"\(task.version)\""
            let resume = task.dueAt
            let pause = resume.addingTimeInterval(-1.999998)
            try await Self.recordCompletedPause(study: assignment.study, start: pause, end: resume, on: app)
            try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                try await TaskClock.$source.withValue({ resume.addingTimeInterval(1) }) {
                    await #expect {
                        try await service.startTaskSession(task: task.id, tag: tag, session: UUID(), language: language, startedAt: pause)
                    } throws: { ($0 as? ServerError)?.detail == "The task session started while the study was paused" }
                    #expect(try await Fixture.count("task_sessions", on: app) == 0)

                    let session = try await service.startTaskSession(
                        task: task.id, tag: tag, session: UUID(), language: language, startedAt: resume
                    )
                    #expect(session.startedAt == (try TaskOccurrenceStore.microseconds(resume)))
                }
            }
        }
    }

    @Test(arguments: [false, true])
    func pendingOutcomeAfterResumeRefusesConfirmedStartDuringPause(failure: Bool) async throws {
        try await PublicationWorkflowFixtures.withApp(validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let assignment = try await Fixture.assign(app: app, researcher: researcher)
            let task = assignment.task
            let service = app.grove[ConsentService.self]
            let pause = TaskClock.now().flooredToSecond.addingTimeInterval(7.000002)
            let resume = pause.addingTimeInterval(2)
            try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                // The pause that covers the start is recorded only after the confirmation.
                let session = try await TaskClock.$source.withValue({ pause.addingTimeInterval(1) }) {
                    try await service.startTaskSession(
                        task: task.id,
                        tag: "\"\(task.version)\"",
                        session: UUID(),
                        language: try #require(LanguageTag(rawValue: "en-US")),
                        startedAt: pause
                    )
                }
                try await Self.recordCompletedPause(study: assignment.study, start: pause, end: resume, on: app)
                let outcome = resume.flooredToSecond.addingTimeInterval(1)
                let submit = try Self.submission(session, recorded: outcome, failure: failure, on: app)
                await Self.expectRefusal(submit, at: outcome, detail: "The task session started while the study was paused")
                #expect(try await Fixture.count("task_sessions", on: app) == 1)
                #expect(try await Fixture.count(failure ? "task_failures" : "task_completions", on: app) == 0)
                #expect(try await Fixture.stored(task.id, on: app).version == task.version)
            }
        }
    }

    @Test
    func completionRechecksPauseCoverageAfterUploading() async throws {
        let storage = PublicationStorage()
        try await PublicationWorkflowFixtures.withApp(storageProvider: storage, validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let assignment = try await Fixture.assign(app: app, researcher: researcher)
            let task = assignment.task
            try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                let session = try await Fixture.start(task, on: app)
                let pause = session.startedAt.flooredToSecond.addingTimeInterval(2)
                let resume = pause.addingTimeInterval(2)
                let submit = try Self.submission(session, recorded: pause, failure: false, on: app)
                let uploads = await storage.uploads.count
                await storage.afterNextUpload {
                    try await Self.recordCompletedPause(study: assignment.study, start: pause, end: resume, on: app)
                }
                await Self.expectRefusal(submit, at: resume, detail: "The task response was authored while the study was paused")
                #expect(await storage.uploads.count == uploads + 1)
                #expect(try await Fixture.count("task_completions", on: app) == 0)
                #expect(try await Fixture.stored(task.id, on: app).version == task.version)
            }
        }
    }

    @Test(arguments: [false, true], [0.5, 301.0])
    func clockRollbackAtTheWatermarkRefusesAPendingOutcome(failure: Bool, seconds: TimeInterval) async throws {
        try await PublicationWorkflowFixtures.withApp(validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let task = try await Fixture.assign(app: app, researcher: researcher, finite: true).task
            try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                let session = try await Fixture.start(task, on: app)
                let recorded = session.startedAt.flooredToSecond.addingTimeInterval(2)
                let submit = try Self.submission(session, recorded: recorded, failure: failure, on: app)
                let error = if seconds <= TaskResultEvidence.clockTolerance {
                    TaskResultEvidence.futureOutcome
                } else {
                    failure ? TaskResultEvidence.deviceTimeBeyondCeiling : TaskResultEvidence.invalidOutput
                }
                let clock = AdvancingTaskClock(before: recorded, after: recorded.addingTimeInterval(-seconds), earlierReads: failure ? 1 : 3)
                await TaskClock.$source.withValue({ clock.read() }) {
                    await #expect { try await submit() } throws: {
                        ($0 as? ServerError)?.status == error.status && ($0 as? ServerError)?.detail == error.detail
                    }
                }
                #expect(try await Fixture.count(failure ? "task_failures" : "task_completions", on: app) == 0)
                #expect(try await Fixture.stored(task.id, on: app).version == task.version)
            }
        }
    }
}


extension TaskOutcomeTimingTests {
    @Test(arguments: [false, true])
    func assignmentDueDuringPauseOnlyAcceptsAnEarlierStart(reconcile: Bool) async throws {
        try await PublicationWorkflowFixtures.withApp(validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let assignment = try await Fixture.assign(app: app, researcher: researcher, sameDay: true)
            let task = assignment.task
            let service = app.grove[ConsentService.self]
            let tag = "\"\(task.version)\""
            let language = try #require(LanguageTag(rawValue: "en-US"))
            let pause = task.dueAt
            let resume = pause.addingTimeInterval(2.000002)
            let afterResume = resume.addingTimeInterval(1)
            let beforePause = pause.addingTimeInterval(-0.000001)
            let cutoff = try #require(task.cutoffAt)
            try #require(task.opensAt < beforePause)
            try #require(afterResume < cutoff)
            try await Self.recordCompletedPause(study: assignment.study, start: pause, end: resume, on: app)
            try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                if reconcile {
                    let page = try await service.taskPage(enrollmentID: task.enrollmentId.requireId(), cursor: assignment.checkpoint, limit: 100)
                    #expect(page.invalidated.contains(task.id))
                }
                for now in [beforePause, afterResume] {
                    for start in [resume, afterResume] {
                        let startSession: @Sendable () async throws -> Components.Schemas.TaskSession = {
                            try await service.startTaskSession(task: task.id, tag: tag, session: UUID(), language: language, startedAt: start)
                        }
                        await Self.expectRefusal(startSession, at: now, detail: "The task is no longer assigned")
                    }
                }
                #expect(try await Fixture.count("task_sessions", on: app) == 0)

                let session = try await TaskClock.$source.withValue({ afterResume }) {
                    try await service.startTaskSession(task: task.id, tag: tag, session: UUID(), language: language, startedAt: beforePause)
                }
                #expect(session.startedAt == (try TaskOccurrenceStore.microseconds(beforePause)))
                #expect(try await Fixture.count("task_sessions", on: app) == 1)
            }
        }
    }

    @Test(arguments: [false, true])
    func pendingOutcomeRefusesStartConfirmedBeforeCancellation(failure: Bool) async throws {
        try await PublicationWorkflowFixtures.withApp(validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let assignment = try await Fixture.assign(app: app, researcher: researcher, sameDay: true)
            let task = assignment.task
            let service = app.grove[ConsentService.self]
            let pause = task.dueAt
            let resume = pause.addingTimeInterval(2)
            let outcome = resume.addingTimeInterval(1)
            let cutoff = try #require(task.cutoffAt)
            try #require(outcome < cutoff)
            try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                let session = try await TaskClock.$source.withValue({ resume.addingTimeInterval(0.5) }) {
                    try await service.startTaskSession(
                        task: task.id,
                        tag: "\"\(task.version)\"",
                        session: UUID(),
                        language: try #require(LanguageTag(rawValue: "en-US")),
                        startedAt: resume
                    )
                }
                try await Self.recordCompletedPause(study: assignment.study, start: pause, end: resume, on: app)
                let submit = try Self.submission(session, recorded: outcome, failure: failure, on: app)
                await Self.expectRefusal(submit, at: outcome, detail: "The task is no longer assigned")
                #expect(try await Fixture.count(failure ? "task_failures" : "task_completions", on: app) == 0)
                #expect(try await Fixture.stored(task.id, on: app).version == task.version)
            }
        }
    }
}
