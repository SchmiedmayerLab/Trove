//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import HTTPTypes
import OpenAPIRuntime
import Testing
@testable import Trove
import TroveAPIClient
import UserNotifications


@MainActor
@Suite(.timeLimit(.minutes(1)))
struct ParticipantTaskReminderTests {
    typealias Occurrence = Components.Schemas.ParticipantTaskOccurrence
    typealias Reminders = ParticipantTaskReminders

    final class Center: Reminders.NotificationCenter {
        var status: UNAuthorizationStatus = .authorized
        var pending = [Reminders.PendingRequest]()
        var delivered = [String]()
        var added = [Reminders.Reminder]()
        var afterAdd: () -> Void = {}
        var afterRemovePending: ([String]) -> Void = { _ in }

        func authorizationStatus() async -> UNAuthorizationStatus { status }
        func requestAuthorization() async throws -> Bool { true }
        func pendingRequests() async -> [Reminders.PendingRequest] { pending }
        func deliveredIdentifiers() async -> [String] { delivered }

        func removePending(_ identifiers: [String]) {
            pending.removeAll { identifiers.contains($0.identifier) }
            afterRemovePending(identifiers)
        }

        func removeDelivered(_ identifiers: [String]) {
            delivered.removeAll { identifiers.contains($0) }
        }

        func add(_ reminder: Reminders.Reminder) async throws {
            await Task.yield()
            added.append(reminder)
            pending.append(.init(identifier: reminder.identifier, date: reminder.date))
            afterAdd()
        }
    }

    @Test
    func plansPublishedTimeOnTheDueDayAndDefaultsToDueAt() throws {
        let now = try instant("2026-03-10T00:00:00Z")
        let due = try instant("2026-03-11T02:00:00Z")
        var timed = occurrence("timed", opens: now, due: due)
        timed.timeZone = "America/Los_Angeles"
        timed.reminderTime = .init(hour: 8, minute: 15)
        let fallback = occurrence("due", opens: now, due: due)
        let wallTime = try instant("2026-03-10T15:15:00Z")

        #expect(Reminders.plan([fallback, timed], now: now) == [
            .init(identifier: identifier("timed"), date: wallTime),
            .init(identifier: identifier("due"), date: due)
        ])
    }

    @Test(arguments: [
        ["2026-03-08T19:00:00Z", "2026-03-08T10:00:00Z", "2"],
        ["2026-11-01T20:00:00Z", "2026-11-01T08:30:00Z", "1"]
    ])
    func resolvesSpringGapAndFirstFallHour(fixture: [String]) throws {
        let due = try instant(fixture[0])
        let expected = try instant(fixture[1])
        let hour = try #require(Int(fixture[2]))
        let now = due.addingTimeInterval(-86_400)
        var task = occurrence("dst", opens: now, due: due)
        task.timeZone = "America/Los_Angeles"
        task.reminderTime = .init(hour: hour, minute: 30)

        #expect(Reminders.plan([task], now: now).map(\.date) == [expected])
    }

    @Test
    func excludesDisabledClosedStagedAndOutOfWindowReminders() throws {
        let now = try instant("2026-03-10T00:00:00Z")
        let due = now.addingTimeInterval(3_600)
        let open = occurrence("open", opens: due, due: due)
        var disabled = occurrence("disabled", opens: now, due: due)
        disabled.notification = false
        var past = occurrence("past", opens: now, due: now)
        past.opensAt = now.addingTimeInterval(-60)
        let beforeOpening = occurrence("early", opens: due.addingTimeInterval(1), due: due)
        var atCutoff = occurrence("cutoff", opens: now, due: due)
        atCutoff.cutoffAt = due
        var invalidZone = occurrence("bad-zone", opens: now, due: due)
        invalidZone.timeZone = "Invalid/Zone"
        invalidZone.reminderTime = .init(hour: 2)
        var invalidTime = occurrence("bad-time", opens: now, due: due)
        invalidTime.reminderTime = .init(hour: 24)
        let staged = occurrence("staged", opens: now, due: due)
        let closed = [Occurrence.StatePayload.completed, .failed, .cancelled].map { state in
            var task = occurrence(state.rawValue, opens: now, due: due)
            task.state = state
            return task
        }

        let items = [open, disabled, past, beforeOpening, atCutoff, invalidZone, invalidTime, staged] + closed
        #expect(Reminders.plan(items, now: now, excluding: [staged.id]).map(\.identifier) == [identifier(open.id)])
    }

    @Test
    func capsTheEarliestDistinctRequests() throws {
        let now = try instant("2026-03-10T00:00:00Z")
        let due = now.addingTimeInterval(3_600)
        let tasks = (100..<160).map { occurrence(String($0), opens: now, due: due) }
        let first = occurrence("earlier", opens: now, due: due.addingTimeInterval(-60))
        let planned = Reminders.plan(Array(tasks.reversed()) + [first, first], now: now)

        #expect(planned.count == 48)
        #expect(planned.first?.identifier == identifier(first.id))
        #expect(planned.last?.identifier == identifier("146"))
    }

    @Test
    func reconcilesAcceptedOutcomesAndSignOutWithoutTouchingOtherNotifications() async throws {
        let now = try instant("2026-03-10T00:00:00Z")
        let due = now.addingTimeInterval(3_600)
        let center = Center()
        let reminders = Reminders(center: center, now: { now })
        let stillOpen = occurrence("seen", opens: now.addingTimeInterval(-600), due: now.addingTimeInterval(-60))
        var accepted = occurrence("accepted", opens: now, due: due)
        accepted.state = .completed
        let retained = occurrence("retained", opens: now, due: due)
        let changed = occurrence("changed", opens: now, due: due)
        let staged = occurrence("staged", opens: now, due: due)
        center.pending = [
            .init(identifier: identifier(accepted.id), date: due),
            .init(identifier: identifier(retained.id), date: due),
            .init(identifier: identifier(changed.id), date: now),
            .init(identifier: identifier(staged.id), date: due),
            .init(identifier: "other", date: due)
        ]
        center.delivered = [identifier(stillOpen.id), identifier(accepted.id), identifier(staged.id), "other"]

        try await reminders.reconcile([accepted, retained, changed, stillOpen, staged], excluding: [staged.id], isCurrent: { true })
        #expect(center.pending.map(\.identifier) == [identifier(retained.id), "other", identifier(changed.id)])
        #expect(center.added.map(\.identifier) == [identifier(changed.id)])
        #expect(center.delivered == [identifier(stillOpen.id), "other"])

        await reminders.removeAll()
        #expect(center.pending.map(\.identifier) == ["other"])
        #expect(center.delivered == ["other"])
    }

    @Test
    func reservesCapacityForOtherRequestsAndClearsTasksWhenAuthorizationIsDenied() async throws {
        let now = try instant("2026-03-10T00:00:00Z")
        let due = now.addingTimeInterval(3_600)
        let center = Center()
        let reminders = Reminders(center: center, now: { now })
        let tasks = [occurrence("first", opens: now, due: due), occurrence("second", opens: now, due: due)]
        center.pending = (0..<63).map { .init(identifier: "other-\($0)", date: nil) }
        center.status = .provisional
        try await reminders.reconcile(tasks, isCurrent: { true })
        #expect(center.added.map(\.identifier) == [identifier("first")])
        #expect(center.pending.count == 64)

        center.status = .denied
        center.delivered = [identifier("old"), "other-0"]
        try await reminders.reconcile(tasks, isCurrent: { true })
        #expect(center.pending.count == 63)
        #expect(center.delivered == ["other-0"])
    }

    @Test(arguments: [false, true])
    func undoesAnAddThatFinishesAfterSessionLossOrCancellation(cancel: Bool) async throws {
        let now = try instant("2026-03-10T00:00:00Z")
        let due = now.addingTimeInterval(3_600)
        let center = Center()
        let reminders = Reminders(center: center, now: { now })
        var current = true
        center.afterAdd = {
            if cancel {
                withUnsafeCurrentTask { $0?.cancel() }
            } else {
                current = false
            }
        }
        let operation = Task {
            try await reminders.reconcile([
                occurrence("first", opens: now, due: due),
                occurrence("second", opens: now, due: due)
            ], isCurrent: { current })
        }
        try await operation.value
        #expect(center.added.map(\.identifier) == [identifier("first")])
        #expect(center.pending.isEmpty)
        #expect(center.delivered.isEmpty)
    }

    @Test
    func obsoleteCleanupLeavesTheLatestSessionRemindersInPlace() async throws {
        let now = try instant("2026-03-10T00:00:00Z")
        let due = now.addingTimeInterval(3_600)
        let issuer = try #require(URL(string: "https://example.invalid"))
        let outgoing = KeycloakSessionSnapshot(generation: UUID(), issuer: issuer, subject: "outgoing")
        let incoming = KeycloakSessionSnapshot(generation: UUID(), issuer: issuer, subject: "incoming")
        let center = Center()
        let reminders = Reminders(center: center, now: { now })
        var current: KeycloakSessionSnapshot? = outgoing

        await reminders.synchronizeSession(outgoing) { current == outgoing }
        try await reminders.reconcile([occurrence("old", opens: now, due: due)], isCurrent: { current == outgoing })
        center.delivered = [identifier("old"), "other"]
        current = incoming
        await reminders.synchronizeSession(incoming) { current == incoming }
        #expect(center.pending.isEmpty)
        #expect(center.delivered == ["other"])

        try await reminders.reconcile([occurrence("new", opens: now, due: due)], isCurrent: { current == incoming })
        await reminders.synchronizeSession(nil) { current == nil }
        await reminders.synchronizeSession(outgoing) { current == outgoing }
        await reminders.synchronizeSession(incoming) { current == incoming }
        #expect(center.pending.map(\.identifier) == [identifier("new")])
        #expect(center.delivered == ["other"])
    }

    func instant(_ value: String) throws -> Date {
        try #require(ISO8601DateFormatter().date(from: value))
    }

    func identifier(_ id: String) -> String {
        Reminders.identifierPrefix + id
    }

    func occurrence(_ id: String, opens: Date, due: Date) -> Occurrence {
        .init(
            id: id,
            enrollmentId: "enrollment",
            publicationId: "publication",
            revision: 1,
            artifactId: "artifact",
            bundleSha256: "bundle",
            componentId: "component",
            scheduleId: "schedule",
            sha256: "questionnaire",
            questionnaireCanonical: "https://example.org/questionnaire|1",
            language: "en",
            administrationLanguages: ["en"],
            opensAt: opens,
            dueAt: due,
            timeZone: "UTC",
            notification: true,
            state: .assigned,
            version: 1,
            assignedAt: opens,
            resultReferences: []
        )
    }
}


extension ParticipantTaskReminderTests {
    private struct WithdrawalHTTP: ClientTransport {
        let enrollment: Trove.Enrollment

        func send(
            _ request: HTTPRequest, body: HTTPBody?, baseURL: URL, operationID: String
        ) async throws -> (HTTPResponse, HTTPBody?) {
            try #require(operationID == Operations.PostParticipantEnrollmentsEnrollmentIdWithdraw.id)
            try #require(request.method == .post)
            try #require(request.path?.hasSuffix("/participant/enrollments/\(enrollment.id)/withdraw") == true)
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            return (.init(status: .ok, headerFields: [.contentType: "application/json"]), HTTPBody(try encoder.encode(enrollment)))
        }
    }

    @Test
    func confirmedWithdrawalCancelsOnlyThatEnrollmentsReminder() async throws {
        let root = URL.temporaryDirectory.appending(path: "trove-reminder-withdrawal-\(UUID())", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let lifecycle = KeycloakSessionLifecycle()
        let issuer = try #require(URL(string: "https://identity.example.test/realm"))
        try lifecycle.install(subject: "participant", issuer: issuer, for: lifecycle.generation)
        let session = try #require(lifecycle.snapshot)
        let now = try instant("2026-03-10T00:00:00Z")
        let center = Center()
        let api = TroveAPIModule(sessionLifecycle: lifecycle, applicationSupport: root, reminders: Reminders(center: center, now: { now }))
        let target = try await cacheReminder("withdrawn", in: api, session: session, now: now)
        let retained = try await cacheReminder("retained", in: api, session: session, now: now)
        try await api.reconcileParticipantTaskReminders(for: session)
        let withdrawnRequest = identifier("withdrawn")
        let retainedRequest = identifier("retained")
        try #require(Set(center.pending.map(\.identifier)) == [withdrawnRequest, retainedRequest])
        center.added.removeAll()

        let removals = AsyncStream<[String]>.makeStream()
        defer { removals.continuation.finish() }
        center.afterRemovePending = { identifiers in
            if !identifiers.isEmpty {
                removals.continuation.yield(identifiers)
            }
        }
        var confirmed = target
        confirmed.withdrawnAt = now
        confirmed.stateVersion += 1
        let client = Client(serverURL: Config.apiBaseURL, configuration: .trove, transport: WithdrawalHTTP(enrollment: confirmed))
        let model = EnrollmentModel(transport: .init(
            session: { api.sessionSnapshot },
            list: { _ in [target, retained] },
            enroll: { _, _, _ in throw EnrollmentModelError.enrollmentStateUnavailable },
            // Substitute HTTP while keeping the module's durable stop and reminder refresh.
            stopCollection: { owner, id in
                try await api.stopCollection(enrollmentId: id, for: owner)
            },
            stoppedEnrollments: { try await api.stoppedEnrollments(for: $0) },
            withdraw: { _, id in
                try await client.postParticipantEnrollmentsEnrollmentIdWithdraw(.init(path: .init(enrollmentId: id))).ok.body.json
            }
        ))
        await model.refresh()
        try await model.withdraw(enrollmentId: target.id)
        #expect(model.latestEnrollment(forStudy: target.studyId) == confirmed)
        var observed = removals.stream.makeAsyncIterator()
        let removed = try #require(await observed.next())
        #expect(removed == [withdrawnRequest])
        #expect(try await api.stoppedEnrollments(for: session) == [target.id])
        #expect(center.pending.map(\.identifier) == [retainedRequest])
        #expect(center.added.isEmpty)
    }

    func cacheReminder(
        _ name: String, in api: TroveAPIModule, session: KeycloakSessionSnapshot, now: Date
    ) async throws -> Trove.Enrollment {
        let study = TroveAPIModule.SavedTaskStudy(study: UUID(), enrollment: UUID(), title: name)
        let enrollmentID = study.enrollment.uuidString.lowercased()
        var task = occurrence(name, opens: now, due: now.addingTimeInterval(3_600))
        task.enrollmentId = enrollmentID
        task.publicationId = UUID().uuidString.lowercased()
        task.artifactId = UUID().uuidString.lowercased()
        task.bundleSha256 = String(repeating: "c", count: 64)
        task.componentId = UUID().uuidString.lowercased()
        task.scheduleId = UUID().uuidString.lowercased()
        task.sha256 = String(repeating: "d", count: 64)
        try await api.withParticipantJournal(for: session) { _, scope, root in
            let directory = try HealthDataStorage.directory(for: scope, root: root)
            let file = directory.appending(path: "tasks-\(enrollmentID).json")
            let snapshot = TroveAPIModule.ParticipantTaskSnapshot(version: 1, items: [task], study: study)
            try JSONEncoder().encode(snapshot).write(to: file)
        }
        return .init(
            id: enrollmentID,
            studyId: study.study.uuidString.lowercased(),
            participantId: session.subject,
            currentRevision: 1,
            stateVersion: 1,
            enrolledAt: now,
            studyExecution: .active
        )
    }
}
