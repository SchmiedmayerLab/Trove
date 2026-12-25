// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import GroveScheduler
import GroveStudyDefinition
import SQLKit
import Testing
import TroveAPIServer
import TroveAPITypes
@testable import TroveServer
import VaporTesting


/// Accepting a revision assigns open work again under that revision, unless it was answered or started.
struct TaskReissueTests {
    private typealias Fixture = TaskCompletionFixture
    typealias Item = TaskOccurrenceStore.Item

    static func asParticipant<Value: Sendable>(_ body: @Sendable () async throws -> Value) async throws -> Value {
        try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) { try await body() }
    }

    /// The occurrences of the task's schedule that are visible at `now` and were due before `limit`.
    static func occurrences(
        of task: Item, on app: Application, before limit: Date = .distantFuture, now: Date? = nil
    ) async throws -> [Item] {
        let snapshot = try await Fixture.drain(app.grove[ConsentService.self], enrollment: task.enrollmentId.requireId(), from: nil, now: now)
        return snapshot.items.filter { $0.scheduleId == task.scheduleId && $0.dueAt < limit }
    }

    /// Accepts the next revision and returns the acceptance time.
    static func adopt(_ task: Item, revision: Int, on app: Application) async throws -> Date {
        let consent = try await ClinicalEventStoreTests.acceptConsent(enrollmentID: task.enrollmentId.requireId(), on: app, revision: revision)
        return try #require(consent.createdAt)
    }

    /// Adds an occurrence of the template's schedule with an earlier due time.
    static func insert(_ template: Item, due: Date, on app: Application, cutoff: Date? = nil) async throws -> Item {
        let sql = try #require(app.db as? any SQLDatabase)
        let enrollment = try template.enrollmentId.requireId()
        let publication = try template.publicationId.requireId()
        let row = try #require(try await sql.raw(
            "SELECT MAX(assigned_version) AS version FROM task_occurrences WHERE enrollment_id = \(bind: enrollment)"
        )
            .first())
        var item = template
        item.dueAt = try TaskOccurrenceStore.microseconds(due)
        item.cutoffAt = try cutoff.map(TaskOccurrenceStore.microseconds)
        item.id = try TaskOccurrenceID.make(
            enrollment: enrollment, publication: publication, schedule: template.scheduleId.requireId(), due: item.dueAt
        )
        item.version = try row.decode(column: "version", as: Int64.self) + 1
        let projection = try TaskOccurrenceStore.encode(item)
        try await sql.raw("""
            INSERT INTO task_occurrences (id, enrollment_id, publication_id, due_at, cutoff_at, assigned_version, assigned_at, projection)
            VALUES (\(bind: item.id), \(bind: enrollment), \(bind: publication), \(bind: item.dueAt), \(bind: item.cutoffAt),
                \(bind: item.version), \(bind: item.assignedAt), \(bind: projection))
            """)
            .run()
        return item
    }

    static func confirm(_ task: Item, startedAt: Date, on app: Application) async throws -> Components.Schemas.TaskSession {
        try await app.grove[ConsentService.self].startTaskSession(
            task: task.id,
            tag: "\"\(task.version)\"",
            session: UUID(),
            language: try #require(LanguageTag(rawValue: "en-US")),
            startedAt: startedAt
        )
    }

    /// The same schedule with another definition or completion policy.
    static func revised(
        _ plan: PublishedTaskSchedule,
        definition: StudyDefinition.ComponentSchedule.ScheduleDefinition? = nil,
        policy: GroveScheduler.AllowedCompletionPolicy? = nil
    ) -> PublishedTaskSchedule {
        .init(
            schedule: .init(
                id: plan.schedule.id,
                componentId: plan.schedule.componentId,
                scheduleDefinition: definition ?? plan.schedule.scheduleDefinition,
                completionPolicy: policy ?? plan.schedule.completionPolicy,
                notifications: .disabled
            ),
            questionnaireSHA256: plan.questionnaireSHA256,
            language: plan.language,
            administrationLanguages: plan.administrationLanguages,
            questionnaireCanonical: plan.questionnaireCanonical
        )
    }

    /// Assigns `plan` under revision 2 and runs `body` with its first occurrence.
    static func withAssignment(
        _ plan: PublishedTaskSchedule, _ body: @escaping @Sendable (Item, UUID, Application) async throws -> Void
    ) async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app, consentCount: 0)
            let (enrollment, study) = (fixture.enrollmentIDs[0], fixture.studyIDs[0])
            try await PublishedStudyFixtures.createPublishedStudy(on: app.db, studyId: study, revision: 2, taskSchedules: [plan])
            try await asParticipant {
                _ = try await ClinicalEventStoreTests.acceptConsent(enrollmentID: enrollment, on: app, revision: 2)
                let snapshot = try await Fixture.drain(app.grove[ConsentService.self], enrollment: enrollment, from: nil)
                try await body(try #require(snapshot.items.first), study, app)
            }
        }
    }

    @Test
    func unansweredBaselineIsAssignedUnderEachAcceptedRevision() async throws {
        try await PublicationWorkflowFixtures.withApp(validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let assignment = try await Fixture.assign(app: app, researcher: researcher, dueOnEnrollment: true)
            let task = assignment.task
            for revision in [task.revision + 1, task.revision + 2] {
                try await Fixture.publish(studyID: assignment.study, app: app, researcher: researcher)
                try await Self.asParticipant {
                    let acceptedAt = try await Self.adopt(task, revision: revision, on: app)
                    let open = try await Self.occurrences(of: task, on: app)
                    let item = try #require(open.first)
                    #expect(open.count == 1 && item.revision == revision && item.id != task.id && item.state == .assigned)
                    #expect(item.dueAt == task.dueAt && item.cutoffAt == task.cutoffAt && item.opensAt >= acceptedAt)
                    #expect(try await Self.occurrences(of: task, on: app) == open)
                }
            }
            try await Self.asParticipant {
                let item = try #require(try await Self.occurrences(of: task, on: app).first)
                let session = try await Fixture.start(item, on: app)
                let receipt = try await Fixture.complete(item.id, session: session, bytes: Fixture.response(for: session), on: app)
                #expect(receipt.revision == item.revision)
            }
        }
    }

    @Test(arguments: [false, true])
    func answeredOrStartedBaselineIsNotAssignedAgain(answersBeforeAdoption: Bool) async throws {
        try await PublicationWorkflowFixtures.withApp(validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let assignment = try await Fixture.assign(app: app, researcher: researcher, dueOnEnrollment: true)
            let task = assignment.task
            try await Fixture.publish(studyID: assignment.study, app: app, researcher: researcher)
            try await Self.asParticipant {
                let session = try await Fixture.start(task, on: app)
                let bytes = try Fixture.response(for: session)
                if answersBeforeAdoption {
                    _ = try await Fixture.complete(task.id, session: session, bytes: bytes, on: app)
                }
                _ = try await Self.adopt(task, revision: task.revision + 1, on: app)
                if !answersBeforeAdoption {
                    #expect(try await Self.occurrences(of: task, on: app).isEmpty)
                    _ = try await Fixture.complete(task.id, session: session, bytes: bytes, on: app)
                }
                let items = try await Self.occurrences(of: task, on: app)
                #expect(items.map(\.id) == [task.id] && items.first?.state == .completed)
            }
        }
    }

    /// Work due later on the adoption day follows the same rule, also after another adoption.
    @Test(arguments: [false, true])
    func workAnsweredBeforeItsDueTimeIsNotAssignedAgain(completes: Bool) async throws {
        try await PublicationWorkflowFixtures.withApp(validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let assignment = try await Fixture.assign(app: app, researcher: researcher, sameDay: true)
            let task = assignment.task
            try await Self.asParticipant {
                let session = try await Fixture.start(task, on: app)
                if completes {
                    _ = try await Fixture.complete(task.id, session: session, bytes: Fixture.response(for: session), on: app)
                }
            }
            for revision in [task.revision + 1, task.revision + 2] {
                try await Fixture.publish(studyID: assignment.study, app: app, researcher: researcher)
                try await Self.asParticipant {
                    let acceptedAt = try await Self.adopt(task, revision: revision, on: app)
                    try #require(acceptedAt < task.dueAt)
                    let items = try await Self.occurrences(of: task, on: app)
                    #expect(items.filter { $0.dueAt == task.dueAt }.map(\.id) == (completes ? [task.id] : []))
                    // Work of the following days belongs to the accepted revision.
                    let later = items.filter { $0.dueAt > task.dueAt }
                    #expect(!later.isEmpty && later.allSatisfy { $0.revision == revision })
                }
            }
        }
    }

    /// The server learns of an offline session only after the adoption. Work the participant started twice is kept.
    @Test(arguments: [false, true])
    func lateConfirmedSessionRemovesTheUnstartedRepeat(startsRepeat: Bool) async throws {
        try await PublicationWorkflowFixtures.withApp(validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let assignment = try await Fixture.assign(app: app, researcher: researcher, dueOnEnrollment: true)
            let task = assignment.task
            try await Fixture.publish(studyID: assignment.study, app: app, researcher: researcher)
            try await Self.asParticipant {
                let startedAt = try TaskOccurrenceStore.microseconds(Date())
                _ = try await Self.adopt(task, revision: task.revision + 1, on: app)
                let repeated = try #require(try await Self.occurrences(of: task, on: app).first)
                if startsRepeat {
                    let second = try await Fixture.start(repeated, on: app)
                    #expect(second.consentId != assignment.consent.uuidString.lowercased())
                }
                let session = try await Self.confirm(task, startedAt: startedAt, on: app)
                let bytes = try Fixture.response(for: session)
                _ = try await Fixture.complete(task.id, session: session, bytes: bytes, on: app)
                let items = try await Self.occurrences(of: task, on: app)
                #expect(Set(items.map(\.id)) == (startsRepeat ? [task.id, repeated.id] : [task.id]))
                #expect(items.first { $0.id == task.id }?.state == .completed)
            }
        }
    }

    /// A changed completion policy applies to later work. The repeated occurrence keeps its original window.
    @Test
    func openRecurringWorkKeepsItsDueTimeAndWindow() async throws {
        let plan = ParticipantTaskTests.plan(.repeated(.daily(hour: 12), offset: .init(day: 1)), policy: .afterStart)
        try await Self.withAssignment(plan) { template, study, app in
            let now = Date()
            let open = try await Self.insert(template, due: now.addingTimeInterval(-120), on: app)
            let limited = try await Self.insert(template, due: now.addingTimeInterval(-60), on: app, cutoff: now.addingTimeInterval(3_600))
            try await PublishedStudyFixtures.createPublishedStudy(
                on: app.db, studyId: study, revision: 3, taskSchedules: [Self.revised(plan, policy: .sameDay)]
            )
            let acceptedAt = try await Self.adopt(template, revision: 3, on: app)
            let items = try await Self.occurrences(of: template, on: app, before: acceptedAt).sorted { $0.dueAt < $1.dueAt }
            #expect(items.map(\.revision) == [3, 3])
            #expect(items.map(\.dueAt) == [open.dueAt, limited.dueAt] && items.map(\.cutoffAt) == [nil, limited.cutoffAt])
            #expect(items.allSatisfy { $0.opensAt >= acceptedAt })
        }
    }

    @Test
    func expiredOrDroppedWorkIsNotAssignedAgain() async throws {
        let plan = ParticipantTaskTests.plan(.repeated(.daily(hour: 12), offset: .init(day: 1)), policy: .afterStart)
        try await Self.withAssignment(plan) { template, study, app in
            let now = Date()
            let expired = try await Self.insert(template, due: now.addingTimeInterval(-120), on: app, cutoff: now.addingTimeInterval(-60))
            try await PublishedStudyFixtures.createPublishedStudy(on: app.db, studyId: study, revision: 3, taskSchedules: [plan])
            let acceptedAt = try await Self.adopt(template, revision: 3, on: app)
            #expect(try await Self.occurrences(of: template, on: app, before: acceptedAt).map(\.id) == [expired.id])

            let current = try #require(try await Self.occurrences(of: template, on: app).first { $0.revision == 3 })
            _ = try await Self.insert(current, due: now.addingTimeInterval(-30), on: app)
            let other = ParticipantTaskTests.plan(.repeated(.daily(hour: 12), offset: .init(day: 1)))
            try await PublishedStudyFixtures.createPublishedStudy(on: app.db, studyId: study, revision: 4, taskSchedules: [other])
            _ = try await Self.adopt(template, revision: 4, on: app)
            #expect(try await Self.occurrences(of: template, on: app).map(\.id) == [expired.id])
        }
    }

    @Test
    func oneTimeWorkMovedToALaterDayIsAssignedOnce() async throws {
        let plan = ParticipantTaskTests.plan(.once(.event(.enrollment)), policy: .anytime)
        try await Self.withAssignment(plan) { task, study, app in
            let moved = Self.revised(plan, definition: .once(.event(.enrollment, offsetInDays: 3)))
            try await PublishedStudyFixtures.createPublishedStudy(on: app.db, studyId: study, revision: 3, taskSchedules: [moved])
            let acceptedAt = try await Self.adopt(task, revision: 3, on: app)
            let items = try await Self.occurrences(of: task, on: app)
            #expect(items.count == 1 && items.allSatisfy { $0.revision == 3 && $0.dueAt > acceptedAt })
        }
    }

    /// Work due before a pause stays assigned through it. Work that fell due during a pause is not assigned again.
    @Test
    func pauseKeepsEarlierWorkAndExcludesWorkDueDuringIt() async throws {
        try await PublicationWorkflowFixtures.withApp(validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let assignment = try await Fixture.assign(app: app, researcher: researcher, dueOnEnrollment: true)
            let task = assignment.task
            let next = task.revision + 1
            try await Fixture.publish(studyID: assignment.study, app: app, researcher: researcher)
            try await StudyLifecycleFixture.apply(.pause, study: assignment.study, researcher: researcher, on: app)
            let paused = try await Self.insert(task, due: Date(), on: app)
            try await Self.asParticipant {
                let acceptedAt = try await Self.adopt(task, revision: next, on: app)
                #expect(try await Self.occurrences(of: task, on: app, before: acceptedAt).map(\.dueAt) == [task.dueAt])
            }
            try await StudyLifecycleFixture.apply(.resume, study: assignment.study, researcher: researcher, on: app)
            try await Self.asParticipant {
                let items = try await Self.occurrences(of: task, on: app)
                #expect(items.map(\.dueAt) == [task.dueAt] && items.first?.revision == next)
            }

            // The pause has ended. Its due time is excluded from the next adoption as well.
            let current = try #require(try await Self.asParticipant { try await Self.occurrences(of: task, on: app) }.first)
            _ = try await Self.insert(current, due: paused.dueAt, on: app)
            try await Fixture.publish(studyID: assignment.study, app: app, researcher: researcher)
            try await Self.asParticipant {
                _ = try await Self.adopt(task, revision: next + 1, on: app)
                #expect(try await Self.occurrences(of: task, on: app).map(\.dueAt) == [task.dueAt])
            }
        }
    }
}
