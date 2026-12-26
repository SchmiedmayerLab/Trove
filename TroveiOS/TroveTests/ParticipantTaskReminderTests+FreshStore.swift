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


extension ParticipantTaskReminderTests {
    /// Serves one task roster in two pages.
    private struct RosterHTTP: ClientTransport {
        let first: Occurrence
        let second: Occurrence
        private let cursor = UUID().uuidString.lowercased()

        init(first: Occurrence, second: Occurrence) {
            self.first = first
            self.second = second
        }

        func send(_ request: HTTPRequest, body: HTTPBody?, baseURL: URL, operationID: String) async throws -> (HTTPResponse, HTTPBody?) {
            try #require(operationID == Operations.GetParticipantTasks.id && request.method == .get)
            let path = "/participant/enrollments/\(first.enrollmentId)/tasks"
            let page: Components.Schemas.ParticipantTaskPage
            if request.path == path {
                page = .init(snapshotVersion: 3, items: [first], invalidated: [], nextCursor: cursor)
            } else {
                try #require(request.path == path + "?cursor=" + cursor)
                page = .init(snapshotVersion: 3, items: [second], invalidated: [], checkpoint: UUID().uuidString.lowercased())
            }
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            return (.init(status: .ok, headerFields: [.contentType: "application/json"]), HTTPBody(try encoder.encode(page)))
        }
    }

    @Test
    func restartRetainsPendingOutcomeAndFreshStoreRestoresOnlyAcknowledgedWork() async throws {
        let root = URL.temporaryDirectory.appending(path: "trove-task-store-\(UUID())", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let original = root.appending(path: "original", directoryHint: .isDirectory)
        let fresh = root.appending(path: "fresh", directoryHint: .isDirectory)
        let study = TroveAPIModule.SavedTaskStudy(study: UUID(), enrollment: UUID(), title: "Tasks")
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let assigned = assignment(enrollment: study.enrollment, now: now)
        var completed = assigned
        completed.id = String(repeating: "a", count: 64)
        completed.dueAt = now.addingTimeInterval(3_600)
        completed.state = .completed
        completed.version = 3
        completed.resultReferences = [UUID().uuidString.lowercased()]

        let http = RosterHTTP(first: assigned, second: completed)

        let command: TaskOutcomeCommand
        do {
            let (api, owner) = try launchStore(at: original, center: Center(), http: http, now: now)
            try await api.refreshParticipantTasks(study: study, for: owner)
            command = try await stageLocalFailure(in: api, owner: owner, task: assigned, now: now)
        }

        let restartCenter = Center()
        let (restarted, owner) = try launchStore(at: original, center: restartCenter, http: http, now: now)
        try await restarted.reconcileParticipantTaskReminders(for: owner)
        let status = try await restarted.cachedParticipantTaskStatus(id: assigned.id, enrollmentID: assigned.enrollmentId, for: owner)
        #expect(status.assignment == assigned)
        #expect(status.outcome == .pending(command))
        #expect(restartCenter.pending.isEmpty)

        let freshCenter = Center()
        let (installed, session) = try launchStore(at: fresh, center: freshCenter, http: http, now: now)
        #expect(try await installed.cachedParticipantTasks(enrollment: study.enrollment, for: session) == nil)
        try await installed.refreshParticipantTasks(study: study, for: session)
        let restored = try await installed.cachedParticipantTasks(enrollment: study.enrollment, for: session)
        #expect(restored?.study == study)
        #expect(restored?.version == 3)
        #expect(restored?.items == [completed, assigned])
        let local = try await installed.cachedParticipantTaskStatus(id: assigned.id, enrollmentID: assigned.enrollmentId, for: session)
        #expect(local.outcome == nil)
        try await installed.withParticipantJournal(for: session) { journal, scope, _ in
            let pending = try await journal.pendingTaskOutcomes(expectedScope: scope)
            let retained = try await journal.retainedTaskAssignments(enrollment: study.enrollment, expectedScope: scope)
            #expect(pending.isEmpty)
            #expect(retained.isEmpty)
        }
        #expect(freshCenter.pending.map(\.identifier) == [Reminders.identifierPrefix + assigned.id])
    }

    private func launchStore(
        at directory: URL, center: Center, http: RosterHTTP, now: Date
    ) throws -> (TroveAPIModule, KeycloakSessionSnapshot) {
        let issuer = try #require(URL(string: "https://identity.example.test/realm"))
        let lifecycle = KeycloakSessionLifecycle()
        try lifecycle.install(subject: "participant", issuer: issuer, for: lifecycle.generation)
        let reminders = Reminders(center: center, now: { now })
        let api = TroveAPIModule(sessionLifecycle: lifecycle, applicationSupport: directory, reminders: reminders, transport: http)
        api.configure()
        return (api, try #require(lifecycle.snapshot))
    }

    private func stageLocalFailure(
        in api: TroveAPIModule, owner: KeycloakSessionSnapshot, task: Occurrence, now: Date
    ) async throws -> TaskOutcomeCommand {
        let status = try await api.cachedParticipantTaskStatus(id: task.id, enrollmentID: task.enrollmentId, for: owner)
        let assignment = try #require(status.assignment)
        try #require(assignment == task)
        let language = try #require(LanguageTag(rawValue: "en"))
        return try await api.withParticipantJournal(for: owner) { journal, scope, _ in
            let retained = try await journal.beginOfflineTaskSession(for: assignment, language: language, at: now, expectedScope: scope)
            return try await journal.stageTaskOutcome(
                .failure(failedAt: now), for: retained, idempotencyKey: UUID(), expectedScope: scope
            )
        }
    }

    private func assignment(enrollment: UUID, now: Date) -> Occurrence {
        var task = occurrence(String(repeating: "b", count: 64), opens: now, due: now.addingTimeInterval(7_200))
        task.enrollmentId = enrollment.uuidString.lowercased()
        task.publicationId = UUID().uuidString.lowercased()
        task.artifactId = UUID().uuidString.lowercased()
        task.bundleSha256 = String(repeating: "c", count: 64)
        task.componentId = UUID().uuidString.lowercased()
        task.scheduleId = UUID().uuidString.lowercased()
        task.sha256 = String(repeating: "d", count: 64)
        task.version = 2
        return task
    }
}
