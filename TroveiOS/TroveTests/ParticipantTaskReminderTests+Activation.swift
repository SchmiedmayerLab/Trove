//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import Testing
@testable import Trove
import TroveAPIClient


extension ParticipantTaskReminderTests {
    private enum Activation {
        case staged
        case lostReply
        case staleSession
    }

    @Test
    func activationSendsStagedFailureWithoutPriorFlush() async throws {
        try await checkActivation(.staged)
    }

    @Test(arguments: [false, true])
    func activationRepairsStagedReminderAndRecoversLostReceipt(replaceSession: Bool) async throws {
        try await checkActivation(replaceSession ? .staleSession : .lostReply)
    }

    private func checkActivation(_ scenario: Activation) async throws {
        let root = URL.temporaryDirectory.appending(path: "task-recovery-\(UUID())", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let lifecycle = KeycloakSessionLifecycle()
        let issuer = try #require(URL(string: "https://identity.example.invalid/realm"))
        try lifecycle.install(subject: UUID().uuidString.lowercased(), issuer: issuer, for: lifecycle.generation)
        let session = try #require(lifecycle.snapshot)
        let now = try instant("2026-03-10T00:00:00Z")
        let center = Center()
        let reminders = Reminders(center: center, now: { now })
        let saved = TroveAPIModule(sessionLifecycle: lifecycle, applicationSupport: root, reminders: reminders)
        let task = String(repeating: "a", count: 64)
        let enrollment = try await cacheReminder(task, in: saved, session: session, now: now)
        let retained = identifier(String(repeating: "b", count: 64))
        _ = try await cacheReminder(String(repeating: "b", count: 64), in: saved, session: session, now: now)
        try await saved.reconcileParticipantTaskReminders(for: session)
        let command = try await stageFailure(in: saved, for: session, enrollment: enrollment, now: now)
        let http = TaskRecoveryHTTP(command: command, enrollment: enrollment, loseReply: scenario != .staged) {
            #expect(center.pending.map(\.identifier) == [retained])
            #expect(center.delivered == ["other"])
        }
        let api = TroveAPIModule(sessionLifecycle: lifecycle, applicationSupport: root, reminders: reminders, transport: http)
        api.configure()
        if scenario != .staged {
            let study = try #require(UUID(uuidString: enrollment.studyId))
            await #expect(throws: (any Error).self) {
                try await api.sendParticipantOutcome(command, study: study, for: session)
            }
        }
        let pending = try await api.cachedParticipantTaskStatus(id: task, enrollmentID: enrollment.id, for: session)
        try #require(pending.outcome == .pending(command))
        try #require(pending.assignment?.state == .assigned)
        try #require(Set(center.pending.map(\.identifier)) == [identifier(task), retained])
        center.delivered = [identifier(task), "other"]
        center.added.removeAll()
        if scenario == .staleSession {
            try lifecycle.install(subject: session.subject, issuer: issuer, for: lifecycle.invalidate())
            await api.activateParticipantTasks(for: session)
            #expect(await http.operations == [Operations.StartTaskSession.id, Operations.FailParticipantTask.id])
            #expect(Set(center.pending.map(\.identifier)) == [identifier(task), retained])
            return
        }
        try await checkRecovery(api, session: session, command: command, http: http, scenario: scenario)
        #expect(center.pending.map(\.identifier) == [retained])
        #expect(center.added.isEmpty)
    }

    private func stageFailure(
        in api: TroveAPIModule, for session: KeycloakSessionSnapshot, enrollment: Trove.Enrollment, now: Date
    ) async throws -> TaskOutcomeCommand {
        let id = try #require(UUID(uuidString: enrollment.id))
        let snapshot = try await api.cachedParticipantTasks(enrollment: id, for: session)
        let task = try #require(snapshot?.items.first)
        let language = try #require(LanguageTag(rawValue: "en"))
        // Stop once the outcome is saved, before the normal projection task runs.
        return try await api.withParticipantJournal(for: session) { journal, scope, _ in
            let started = try await journal.beginOfflineTaskSession(for: task, language: language, at: now, expectedScope: scope)
            return try await journal.stageTaskOutcome(
                .failure(failedAt: now.addingTimeInterval(20)), for: started, idempotencyKey: UUID(), expectedScope: scope
            )
        }
    }

    private func checkRecovery(
        _ api: TroveAPIModule, session: KeycloakSessionSnapshot, command: TaskOutcomeCommand, http: TaskRecoveryHTTP, scenario: Activation
    ) async throws {
        await api.activateParticipantTasks(for: session)
        let fetch = [Operations.GetParticipantEnrollments.id, Operations.GetParticipantTasks.id]
        let submit = [Operations.StartTaskSession.id, Operations.FailParticipantTask.id]
        let expected = scenario == .staged ? fetch + submit : submit + fetch + [Operations.GetParticipantTaskReceipt.id]
        #expect(await http.operations == expected)
        let status = try await api.cachedParticipantTaskStatus(
            id: command.taskID, enrollmentID: command.session.assignment.enrollmentId, for: session
        )
        if scenario == .staged {
            #expect(status.assignment == command.session.assignment)
        } else {
            #expect(status.assignment?.state == .failed)
        }
        #expect(status.outcome == .accepted)
        let pending = try await api.withParticipantJournal(for: session) { journal, scope, _ in
            try await journal.pendingTaskOutcomes(expectedScope: scope)
        }
        #expect(pending.isEmpty)
    }
}
