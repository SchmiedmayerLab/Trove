// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import GroveStudyDefinition
import SQLKit


/// One piece of work across revisions: a schedule and, for a repeated schedule, its local day.
///
/// A repeated schedule has one time of day, so it is due at most once per local day.
struct TaskWork: Hashable {
    /// A calendar day as written, without the time zone that assigned it.
    struct Day: Hashable {
        let year: Int
        let month: Int
        let day: Int

        init(of date: Date, calendar: Calendar) {
            year = calendar.component(.year, from: date)
            month = calendar.component(.month, from: date)
            day = calendar.component(.day, from: date)
        }
    }

    let schedule: UUID
    /// The day in the time zone that assigned the occurrence, or `nil` for a one-time schedule.
    let day: Day?

    init(plan: PublishedTaskSchedule, due: Date, calendar: Calendar) {
        schedule = plan.schedule.id
        day = plan.isRepeated ? Day(of: due, calendar: calendar) : nil
    }
}


extension PublishedTaskSchedule {
    var isRepeated: Bool {
        if case .repeated = schedule.scheduleDefinition { true } else { false }
    }

    /// When this revision's schedule makes `work` due, or `nil` when it does not. A schedule that changed between
    /// one-time and repeated assigns different work.
    func due(for work: TaskWork, enrolledAt: Date, calendar: Calendar) throws -> Date? {
        guard let day = work.day else {
            return try oneTimeDue(enrolledAt: enrolledAt, calendar: calendar)
        }
        guard isRepeated else {
            return nil
        }
        guard let start = calendar.date(from: DateComponents(year: day.year, month: day.month, day: day.day)) else {
            throw TaskRecurrence.InvalidSchedule()
        }
        let end = try TaskRecurrence.dayBoundary(after: 1, from: start, calendar: calendar)
        return try dates(enrolledAt: enrolledAt, from: calendar.startOfDay(for: start), until: end, calendar: calendar).first
    }
}


extension TaskOccurrenceStore {
    /// A stored occurrence with the work it stands for.
    struct WorkOccurrence {
        let item: Item
        let work: TaskWork
        /// Whether it has an outcome, or a started session whose window is still open.
        let isSettled: Bool
    }

    private struct WorkOrigin: Hashable {
        let schedule: String
        let due: Date

        init(_ item: Item) {
            schedule = item.scheduleId
            due = item.dueAt
        }
    }

    /// The publications of one enrollment, loaded once per reconciliation.
    private struct Publications {
        let database: any Database
        var plans: [UUID: PublishedTaskPlan] = [:]

        mutating func schedule(_ id: UUID, in publication: UUID) async throws -> PublishedTaskSchedule {
            let plan: PublishedTaskPlan
            if let loaded = plans[publication] {
                plan = loaded
            } else {
                guard let stored = try await PublishedStudy.find(publication, on: database) else { throw ConsentCollectionTimeline.inconsistent }
                plan = stored.taskPlan
                plans[publication] = plan
            }
            guard let schedule = plan.schedules.first(where: { $0.schedule.id == id }) else { throw ConsentCollectionTimeline.inconsistent }
            return schedule
        }
    }

    /// A session finishes under the consent in force at its start. A device clock ahead of the server can record a start
    /// after the adoption that replaced this consent. Its outcome is refused.
    private static func sessionCanFinish(_ evidence: String?, timeline: [ConsentCollectionTimeline.Window]) throws -> Bool {
        guard let evidence else {
            return false
        }
        let session = try JSONDecoder().decode(TaskAdmission.self, from: Data(evidence.utf8))
        return timeline.contains { window in
            window.acceptance.consentID == session.consentID && window.acceptance.acceptedAt <= session.startedAt
                && (window.end.map { session.startedAt < $0 } ?? true)
        }
    }

    /// Narrows a query to rows that can stand for `work`. A repeated schedule keeps its local day, so its due times under
    /// two revisions lie within two days of each other in any pair of time zones. A one-time schedule can move to any time.
    static func candidates(for work: [(work: TaskWork, due: Date)]) -> SQLQueryString {
        var conditions: [SQLQueryString] = Set(work.filter { $0.work.day == nil }.map(\.work.schedule)).map { schedule in
            "t.projection LIKE \(bind: "%\(schedule.uuidString.lowercased())%")"
        }
        let dues = work.filter { $0.work.day != nil }.map(\.due)
        if let first = dues.min(), let last = dues.max() {
            let margin: TimeInterval = 2 * 86_400
            conditions.append("""
                (t.due_at >= \(bind: first.addingTimeInterval(-margin)) AND t.due_at <= \(bind: last.addingTimeInterval(margin)))
                """)
        }
        return "(\(conditions.joined(separator: " OR ")))"
    }

    /// The publication that first assigned each schedule at each due time. An occurrence assigned again keeps its due time,
    /// so this tells which revision defined its work, also when a later one changed the schedule between one-time and repeated.
    private func originalPublications(of items: [Item]) async throws -> [WorkOrigin: UUID] {
        guard let first = items.map(\.dueAt).min(), let last = items.map(\.dueAt).max() else {
            return [:]
        }
        let rows = try await sql.raw(
            """
            SELECT publication_id, projection FROM task_occurrences
            WHERE enrollment_id = \(bind: enrollmentID) AND due_at >= \(bind: first) AND due_at <= \(bind: last)
            ORDER BY assigned_version
            """
        )
            .all()
        return try rows.reduce(into: [:]) { origins, row in
            let origin = try WorkOrigin(Self.decode(row.decode(column: "projection", as: String.self)))
            if origins[origin] == nil {
                origins[origin] = try row.decode(column: "publication_id", as: UUID.self)
            }
        }
    }

    /// The occurrences of this enrollment that match `condition`, in assignment order.
    func workOccurrences(
        where condition: SQLQueryString, timeline: [ConsentCollectionTimeline.Window], now: Date
    ) async throws -> [WorkOccurrence] {
        let rows = try await sql.raw(
            """
            SELECT t.projection, s.evidence, \(TaskOutcomeProjection.version) AS outcome_version
            FROM task_occurrences t \(TaskOutcomeProjection.joins) LEFT JOIN task_sessions s ON s.task_id = t.id
            WHERE t.enrollment_id = \(bind: enrollmentID) AND \(condition)
            ORDER BY t.assigned_version
            """
        )
            .all()
        let items = try rows.map { try Self.decode($0.decode(column: "projection", as: String.self)) }
        let origins = try await originalPublications(of: items)
        var publications = Publications(database: database)
        var occurrences: [WorkOccurrence] = []
        for (row, item) in zip(rows, items) {
            guard let id = UUID(uuidString: item.scheduleId), let origin = origins[WorkOrigin(item)] else {
                throw ConsentCollectionTimeline.inconsistent
            }
            let plan = try await publications.schedule(id, in: origin)
            let isOpen = item.cutoffAt.map { now < $0 } ?? true
            let settled = try row.decode(column: "outcome_version", as: Int64?.self) != nil
                || (isOpen && Self.sessionCanFinish(row.decode(column: "evidence", as: String?.self), timeline: timeline))
            occurrences.append(.init(
                item: item,
                work: TaskWork(plan: plan, due: item.dueAt, calendar: try PublishedTaskPlan.calendar(timeZone: item.timeZone)),
                isSettled: settled
            ))
        }
        return occurrences
    }

    /// The part of `work` that is settled under a revision other than `publication`.
    func settledWork(
        of work: [(work: TaskWork, due: Date)], besides publication: UUID, timeline: [ConsentCollectionTimeline.Window], now: Date
    ) async throws -> Set<TaskWork> {
        guard timeline.count > 1, !work.isEmpty else {
            return []
        }
        let settled = try await workOccurrences(
            where: """
                t.publication_id <> \(bind: publication) AND \(Self.candidates(for: work))
                AND (s.id IS NOT NULL OR \(TaskOutcomeProjection.version) IS NOT NULL)
                """,
            timeline: timeline,
            now: now
        )
        return Set(settled.filter(\.isSettled).map(\.work))
    }
}
