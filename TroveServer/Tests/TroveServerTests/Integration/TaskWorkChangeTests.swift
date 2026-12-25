// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import GroveScheduler
import GroveStudyDefinition
import Testing
import TroveAPIServer
import TroveAPITypes
@testable import TroveServer
import VaporTesting


/// Work whose schedule changes its recurrence, type or time zone, and work whose started session runs out.
struct TaskWorkChangeTests {
    private typealias Fixture = TaskCompletionFixture
    private typealias Reissue = TaskReissueTests
    private typealias Definition = StudyDefinition.ComponentSchedule.ScheduleDefinition

    private static func localDay(of item: TaskOccurrenceStore.Item) throws -> TaskWork.Day {
        TaskWork.Day(of: item.dueAt, calendar: try PublishedTaskPlan.calendar(timeZone: item.timeZone))
    }

    /// The weekly revision can include the adoption day, before the acceptance, or leave it out.
    @Test(arguments: [false, true])
    func openDailyWorkIsKeptWhenTheScheduleBecomesWeekly(includesToday: Bool) async throws {
        let plan = ParticipantTaskTests.plan(.repeated(.daily(hour: 12), offset: .init(day: 1)), policy: .anytime)
        try await Reissue.withAssignment(plan) { template, study, app in
            let calendar = try PublishedTaskPlan.calendar(timeZone: template.timeZone)
            let tomorrow = try TaskRecurrence.dayBoundary(after: 1, from: Date(), calendar: calendar)
            let open = try await Reissue.insert(template, due: tomorrow.addingTimeInterval(-1), on: app)
            let weekdays: [Locale.Weekday] = [.sunday, .monday, .tuesday, .wednesday, .thursday, .friday, .saturday]
            let today = calendar.component(.weekday, from: open.dueAt) - 1
            let weekday = weekdays[(today + (includesToday ? 0 : 3)) % 7]
            let weekly = Definition.repeated(.weekly(weekday: weekday, hour: 0), offset: .init(day: 0))
            try await PublishedStudyFixtures.createPublishedStudy(
                on: app.db, studyId: study, revision: 3, taskSchedules: [Reissue.revised(plan, definition: weekly)]
            )
            let acceptedAt = try await Reissue.adopt(template, revision: 3, on: app)
            let items = try await Reissue.occurrences(of: template, on: app)
            // Swift 6.4.2 merges a closure inside #expect with the next one of the same type, so the filter stands outside.
            let kept = items.filter { $0.dueAt == open.dueAt }
            #expect(kept.map(\.revision) == [3])
            let later = items.filter { $0.dueAt != open.dueAt }
            #expect(!later.isEmpty && later.allSatisfy { item in
                item.dueAt > acceptedAt && weekdays[calendar.component(.weekday, from: item.dueAt) - 1] == weekday
            })
        }
    }

    /// The open occurrence survives two adoptions of the other type. A session confirmed late still finds it.
    @Test(arguments: [false, true])
    func openWorkIsKeptWhenTheScheduleChangesItsType(repeats: Bool) async throws {
        try await PublicationWorkflowFixtures.withApp(validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let assignment = try await Fixture.assign(app: app, researcher: researcher, sameDay: repeats, dueOnEnrollment: !repeats)
            let task = assignment.task
            let changed: Definition = repeats
                ? .once(.event(.enrollment, offsetInDays: 3)) : .repeated(.daily(hour: 12), offset: .init(day: 1))
            let startedAt = try TaskOccurrenceStore.microseconds(Date())
            for revision in [task.revision + 1, task.revision + 2] {
                try await TaskWorkTests.publish(changed, of: assignment, app: app, researcher: researcher)
                try await Reissue.asParticipant {
                    _ = try await Reissue.adopt(task, revision: revision, on: app)
                    let items = try await Reissue.occurrences(of: task, on: app)
                    let kept = items.filter { $0.dueAt == task.dueAt }
                    #expect(kept.map(\.revision) == [revision] && kept.first?.cutoffAt == task.cutoffAt)
                    let later = items.filter { $0.dueAt != task.dueAt }
                    #expect(!later.isEmpty && later.allSatisfy { $0.revision == revision && $0.dueAt > task.dueAt })
                }
            }
            try await Reissue.asParticipant {
                _ = try await Reissue.confirm(task, startedAt: startedAt, on: app)
                let items = try await Reissue.occurrences(of: task, on: app)
                #expect(!items.isEmpty && !items.contains { $0.dueAt == task.dueAt })
            }
        }
    }

    @Test
    func excusedWorkIsNotAssignedAgain() async throws {
        try await PublicationWorkflowFixtures.withApp(validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let assignment = try await Fixture.assign(app: app, researcher: researcher, dueOnEnrollment: true)
            let task = assignment.task
            _ = try await LateTaskResponseTests.excuse(assignment, on: app)
            try await TaskWorkTests.publish(.once(.event(.enrollment, offsetInDays: 3)), of: assignment, app: app, researcher: researcher)
            try await Reissue.asParticipant {
                _ = try await Reissue.adopt(task, revision: task.revision + 1, on: app)
                #expect(try await Reissue.occurrences(of: task, on: app).map(\.id) == [task.id])
            }
        }
    }

    /// Each occurrence counts for the local day of the time zone that assigned it.
    @Test(arguments: [false, true])
    func aTimeZoneChangeKeepsOneOccurrencePerLocalDay(completes: Bool) async throws {
        try await PublicationWorkflowFixtures.withApp(validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let assignment = try await Fixture.assign(app: app, researcher: researcher, sameDay: true)
            let task = assignment.task
            let zone = task.timeZone == "UTC" ? "America/Los_Angeles" : "Europe/Berlin"
            if completes {
                try await Reissue.asParticipant {
                    let session = try await Fixture.start(task, on: app)
                    _ = try await Fixture.complete(task.id, session: session, bytes: Fixture.response(for: session), on: app)
                }
            }
            let study = try #require(try await Study.find(assignment.study, on: app.db))
            study.enrollmentPeriod = .init(calendar: .gregorian, timeZone: zone)
            try await study.save(on: app.db)
            try await Fixture.publish(studyID: assignment.study, app: app, researcher: researcher)
            try await Reissue.asParticipant {
                _ = try await Reissue.adopt(task, revision: task.revision + 1, on: app)
                let items = try await Reissue.occurrences(of: task, on: app)
                let days = try items.map(Self.localDay)
                #expect(Set(days).count == days.count)
                let day = try Self.localDay(of: task)
                let kept = try items.filter { try Self.localDay(of: $0) == day }
                #expect(kept.count == 1 && kept.first?.revision == (completes ? task.revision : task.revision + 1))
                #expect(items.contains { $0.timeZone == zone })
            }
        }
    }

    /// A session settles its work only until its window closes. The accepted revision then assigns the work. The late answer
    /// removes that assignment unless the participant answered it too.
    @Test(arguments: [false, true])
    func anExpiredSessionLeavesTheWorkToTheAcceptedRevision(answersBoth: Bool) async throws {
        try await PublicationWorkflowFixtures.withApp(validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let assignment = try await Fixture.assign(app: app, researcher: researcher, sameDay: true, dueOnEnrollment: true)
            let task = assignment.task
            let cutoff = try #require(task.cutoffAt)
            try await TaskWorkTests.publish(.once(.event(.enrollment, offsetInDays: 3)), of: assignment, app: app, researcher: researcher)
            try await Reissue.asParticipant {
                let session = try await Fixture.start(task, on: app)
                let authored = Fixture.authoredTimestamp(at: TaskClock.now())
                _ = try await Reissue.adopt(task, revision: task.revision + 1, on: app)
                #expect(try await Reissue.occurrences(of: task, on: app).isEmpty)

                let assigned = try await Reissue.occurrences(of: task, on: app, now: cutoff.addingTimeInterval(3600))
                let next = try #require(assigned.first)
                #expect(assigned.count == 1 && next.revision == task.revision + 1 && next.dueAt > cutoff)

                let later = max(next.opensAt, cutoff).addingTimeInterval(7200)
                try await TaskClock.$source.withValue({ later }) {
                    if answersBoth {
                        let second = try await Fixture.start(next, on: app)
                        _ = try await Fixture.complete(next.id, session: second, bytes: Fixture.response(for: second), on: app)
                    }
                    let bytes = try Fixture.response(for: session, authored: authored)
                    _ = try await Fixture.complete(task.id, session: session, bytes: bytes, on: app)
                    let items = try await Reissue.occurrences(of: task, on: app, now: later)
                    #expect(Set(items.map(\.id)) == (answersBoth ? [task.id, next.id] : [task.id]))
                    #expect(items.allSatisfy { $0.state == .completed })
                }
            }
        }
    }
}
