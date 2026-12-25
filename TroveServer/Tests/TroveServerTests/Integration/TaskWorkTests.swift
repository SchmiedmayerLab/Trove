// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import GroveStudyDefinition
import SQLKit
import Testing
import TroveAPIServer
import TroveAPITypes
@testable import TroveServer
import VaporTesting


/// A piece of work is a schedule and, for a repeated schedule, its local day. It is assigned at most once across revisions.
struct TaskWorkTests {
    private typealias Fixture = TaskCompletionFixture
    private typealias Reissue = TaskReissueTests
    private typealias Definition = StudyDefinition.ComponentSchedule.ScheduleDefinition

    /// How the next revision moves the due time of the fixture's first schedule.
    enum Move: CaseIterable {
        case baselineToALaterDay, dailyWithinItsDay

        fileprivate var definition: StudyDefinition.ComponentSchedule.ScheduleDefinition {
            switch self {
            case .baselineToALaterDay: .once(.event(.enrollment, offsetInDays: 3))
            case .dailyWithinItsDay: .repeated(.daily(hour: 22), offset: .init(day: 0))
            }
        }
    }

    enum Progress: CaseIterable {
        case unanswered, started, completed
    }

    private static func assign(_ move: Move, app: Application, researcher: String?) async throws -> Fixture.Assignment {
        try await Fixture.assign(
            app: app, researcher: researcher, sameDay: move == .dailyWithinItsDay, dueOnEnrollment: move == .baselineToALaterDay
        )
    }

    /// Publishes a revision that gives the assignment's schedule another definition under the same ID.
    static func publish(
        _ definition: StudyDefinition.ComponentSchedule.ScheduleDefinition,
        of assignment: TaskCompletionFixture.Assignment,
        app: Application,
        researcher: String?
    ) async throws {
        let stored = try #require(try await ComponentSchedule.find(assignment.task.scheduleId.requireId(), on: app.db))
        stored.scheduleData = .init(
            id: stored.scheduleData.id,
            componentId: stored.scheduleData.componentId,
            scheduleDefinition: definition,
            completionPolicy: stored.scheduleData.completionPolicy,
            notifications: stored.scheduleData.notifications
        )
        try await stored.save(on: app.db)
        try await Fixture.publish(studyID: assignment.study, app: app, researcher: researcher)
    }

    /// The visible occurrences of the assignment's work, including its new due time.
    private static func work(_ move: Move, of task: TaskOccurrenceStore.Item, on app: Application) async throws -> [TaskOccurrenceStore.Item] {
        let calendar = try PublishedTaskPlan.calendar(timeZone: task.timeZone)
        return try await Reissue.occurrences(of: task, on: app).filter {
            move == .baselineToALaterDay || calendar.isDate($0.dueAt, inSameDayAs: task.dueAt)
        }
    }

    private static func status(_ study: UUID, on app: Application) async throws -> Components.Schemas.StudyParticipantTaskStatus {
        try await AuthContext.$current.withValue(StudyParticipantStatusTests.reader) {
            let page = try await app.grove[StudyService.self].participantStatusPage(studyID: study, after: nil, limit: 1)
            return try #require(page.items.first?.tasks)
        }
    }

    @Test(arguments: Move.allCases, Progress.allCases)
    func aMovedDueTimeKeepsTheWorkSingle(move: Move, progress: Progress) async throws {
        try await PublicationWorkflowFixtures.withApp(validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let assignment = try await Self.assign(move, app: app, researcher: researcher)
            let task = assignment.task
            try await Self.publish(move.definition, of: assignment, app: app, researcher: researcher)
            try await Reissue.asParticipant {
                if progress != .unanswered {
                    let session = try await Fixture.start(task, on: app)
                    if progress == .completed {
                        _ = try await Fixture.complete(task.id, session: session, bytes: Fixture.response(for: session), on: app)
                    }
                }
                let acceptedAt = try await Reissue.adopt(task, revision: task.revision + 1, on: app)
                let items = try await Self.work(move, of: task, on: app)
                switch progress {
                case .unanswered:
                    let item = try #require(items.first)
                    #expect(items.count == 1 && item.revision == task.revision + 1)
                    #expect(item.dueAt != task.dueAt && item.dueAt > acceptedAt)
                case .started: #expect(items.isEmpty)
                case .completed: #expect(items.map(\.id) == [task.id] && items.first?.state == .completed)
                }
            }
        }
    }

    @Test(arguments: Move.allCases)
    func aLateConfirmedSessionAnswersTheOriginalDueTimeOnly(move: Move) async throws {
        try await PublicationWorkflowFixtures.withApp(validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let assignment = try await Self.assign(move, app: app, researcher: researcher)
            let task = assignment.task
            try await Self.publish(move.definition, of: assignment, app: app, researcher: researcher)
            try await Reissue.asParticipant {
                let startedAt = try TaskOccurrenceStore.microseconds(Date())
                _ = try await Reissue.adopt(task, revision: task.revision + 1, on: app)
                let work = try await Self.work(move, of: task, on: app)
                let moved = try #require(work.first)
                #expect(work.count == 1)
                // The session and its answer stay with the original due time and are refused for the new one.
                #expect(await Fixture.refuses(.conflict) { try await Reissue.confirm(moved, startedAt: startedAt, on: app) })
                #expect(try await Fixture.count("task_sessions", on: app) == 0)
                let session = try await Reissue.confirm(task, startedAt: startedAt, on: app)
                #expect(try await Self.work(move, of: task, on: app).isEmpty)
                let bytes = try Fixture.response(for: session, authored: Fixture.authoredTimestamp(at: startedAt))
                #expect(await Fixture.refuses(.preconditionFailed) {
                    try await Fixture.complete(moved.id, session: session, bytes: bytes, on: app)
                })
                #expect(try await Fixture.count("task_sessions", on: app) == 1)
                #expect(try await Fixture.count("task_completions", on: app) == 0)
                let receipt = try await Fixture.complete(task.id, session: session, bytes: bytes, on: app)
                #expect(receipt.taskId == task.id && receipt.revision == task.revision)
                let answered = try await Self.work(move, of: task, on: app)
                #expect(answered.map(\.id) == [task.id] && answered.first?.dueAt == task.dueAt)
                #expect(answered.first?.state == .completed && answered.first?.resultReferences == [receipt.id])
            }
        }
    }

    /// The device confirms a session of the first revision only after the participant accepted two more.
    @Test
    func aLateConfirmedSessionSettlesTheWorkOfEveryLaterRevision() async throws {
        try await PublicationWorkflowFixtures.withApp(validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let assignment = try await Fixture.assign(app: app, researcher: researcher, dueOnEnrollment: true)
            let task = assignment.task
            let startedAt = try TaskOccurrenceStore.microseconds(Date())
            for revision in [task.revision + 1, task.revision + 2] {
                try await Fixture.publish(studyID: assignment.study, app: app, researcher: researcher)
                try await Reissue.asParticipant {
                    _ = try await Reissue.adopt(task, revision: revision, on: app)
                    #expect(try await Reissue.occurrences(of: task, on: app).map(\.revision) == [revision])
                }
            }
            try await Reissue.asParticipant {
                let session = try await Reissue.confirm(task, startedAt: startedAt, on: app)
                #expect(try await Reissue.occurrences(of: task, on: app).isEmpty)
                _ = try await Fixture.complete(task.id, session: session, bytes: Fixture.response(for: session), on: app)
            }
            try await Fixture.publish(studyID: assignment.study, app: app, researcher: researcher)
            try await Reissue.asParticipant {
                _ = try await Reissue.adopt(task, revision: task.revision + 3, on: app)
                #expect(try await Reissue.occurrences(of: task, on: app).map(\.id) == [task.id])
            }
        }
    }

    /// The new due time passed before the acceptance, so the revision does not assign the work itself.
    @Test(arguments: [false, true])
    func workMovedBeforeTheAcceptanceKeepsItsOriginalDueTime(repeats: Bool) async throws {
        let original: Definition = repeats
            ? .repeated(.daily(hour: 12), offset: .init(day: 1)) : .once(.event(.enrollment, offsetInDays: 3))
        let plan = ParticipantTaskTests.plan(original, policy: .anytime)
        try await Reissue.withAssignment(plan) { template, study, app in
            var open = template
            if repeats {
                // The last second of today lies after the acceptance and on its local day.
                let calendar = try PublishedTaskPlan.calendar(timeZone: template.timeZone)
                let tomorrow = try TaskRecurrence.dayBoundary(after: 1, from: Date(), calendar: calendar)
                open = try await Reissue.insert(template, due: tomorrow.addingTimeInterval(-1), on: app)
            }
            let moved: Definition = repeats
                ? .repeated(.daily(hour: 0), offset: .init(day: 0)) : .once(.event(.enrollment))
            try await PublishedStudyFixtures.createPublishedStudy(
                on: app.db, studyId: study, revision: 3, taskSchedules: [Reissue.revised(plan, definition: moved)]
            )
            let acceptedAt = try await Reissue.adopt(template, revision: 3, on: app)
            try #require(acceptedAt < open.dueAt)
            let items = try await Reissue.occurrences(of: template, on: app)
            let kept = items.filter { $0.dueAt == open.dueAt }
            #expect(kept.map(\.revision) == [3] && kept.first?.cutoffAt == open.cutoffAt)
            #expect(repeats || items == kept)
        }
    }

    @Test
    func statusAndExportCountRemovedAndRepeatedWorkOnce() async throws {
        try await PublicationWorkflowFixtures.withApp(validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let assignment = try await Fixture.assign(app: app, researcher: researcher, dueOnEnrollment: true)
            let task = assignment.task
            #expect(try await Self.status(assignment.study, on: app).open == 1)
            try await Fixture.publish(studyID: assignment.study, app: app, researcher: researcher)
            let repeated = try await Reissue.asParticipant {
                _ = try await Reissue.adopt(task, revision: task.revision + 1, on: app)
                return try #require(try await Reissue.occurrences(of: task, on: app).first)
            }
            let sql = try #require(app.db as? any SQLDatabase)
            let removed = try await sql.raw("SELECT id FROM task_occurrences WHERE invalidated_version IS NOT NULL").all().count
            let status = try await Self.status(assignment.study, on: app)
            #expect(status.due == 1 && status.open == 1 && status.cancelled == removed)

            let bearer = try await FrozenTaskExportTests.exporter()
            let path = try await FrozenTaskExportTests.create(assignment.study, app: app, bearer: bearer)
            let export = try await FrozenTaskExportTests.execute(path, app: app, bearer: bearer)
            #expect(export.members.filter { $0.bundleId == task.id }.map(\.taskStatus) == [.cancelled])
            #expect(export.members.filter { $0.bundleId == repeated.id }.map(\.taskStatus) == [.ready])
        }
    }

    /// The participant answered offline before the adoption and again under the new revision, before the device synchronized.
    /// Both answers are kept for the same due time.
    @Test
    func workAnsweredUnderBothRevisionsKeepsTwoAnswers() async throws {
        try await PublicationWorkflowFixtures.withApp(validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let assignment = try await Fixture.assign(app: app, researcher: researcher, dueOnEnrollment: true)
            let task = assignment.task
            try await Fixture.publish(studyID: assignment.study, app: app, researcher: researcher)
            try await Reissue.asParticipant {
                let startedAt = try TaskOccurrenceStore.microseconds(Date())
                _ = try await Reissue.adopt(task, revision: task.revision + 1, on: app)
                let repeated = try #require(try await Reissue.occurrences(of: task, on: app).first)
                let second = try await Fixture.start(repeated, on: app)
                _ = try await Fixture.complete(repeated.id, session: second, bytes: Fixture.response(for: second), on: app)
                let first = try await Reissue.confirm(task, startedAt: startedAt, on: app)
                _ = try await Fixture.complete(task.id, session: first, bytes: Fixture.response(for: first), on: app)
                let items = try await Reissue.occurrences(of: task, on: app)
                #expect(Set(items.map(\.id)) == [task.id, repeated.id] && items.allSatisfy { $0.state == .completed })
                #expect(Set(items.map(\.dueAt)) == [task.dueAt] && Set(items.map(\.revision)) == [task.revision, task.revision + 1])
            }
            let status = try await Self.status(assignment.study, on: app)
            #expect(status.completed == 2 && status.completedDue == 2 && status.due == 2 && status.open == 0)
        }
    }
}
