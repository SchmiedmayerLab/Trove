//
// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT
//

import Foundation
import TroveAPIClient
import TroveParticipant


extension TroveAPIModule {
    /// Restores the committed reminders before the roster, task and upload requests of the recovery.
    func activateParticipantTasks(for session: KeycloakSessionSnapshot) async {
        try? await reconcileParticipantTaskReminders(for: session)
        guard !Task.isCancelled, sessionSnapshot == session else {
            return
        }
        try? await recoverParticipantTasks(for: session)
    }

    /// Foreground recovery uses current enrollment and assignment authority before replaying anything.
    func recoverParticipantTasks(for session: KeycloakSessionSnapshot) async throws {
        let saved = try await recoverableTaskStudies(for: session)
        guard !saved.isEmpty else {
            return
        }
        let client = try requireClient(for: session)
        let enrollments = try await client.getParticipantEnrollments(.init()).ok.body.json
        try validateSession(session)
        for (study, isStopped) in saved {
            try Task.checkCancellation()
            guard let enrollment = enrollments.first(where: {
                UUID(uuidString: $0.id) == study.enrollment && UUID(uuidString: $0.studyId) == study.study
            }) else {
                continue
            }
            do {
                if enrollment.withdrawnAt != nil || enrollment.studyExecution == .closed {
                    if !isStopped {
                        try await stopCollection(enrollmentId: study.enrollment.uuidString, for: session)
                    }
                    // A withdrawn enrollment has no receipt lookup. A closed study is asked about each response first.
                    let isWithdrawn = enrollment.withdrawnAt != nil
                    if !isWithdrawn {
                        try await recoverReceiptsAfterClosure(of: study, session: session)
                    }
                    try await withParticipantJournal(for: session) { journal, scope, _ in
                        try await journal.discardRefusedTaskOutcomes(
                            enrollment: study.enrollment, afterWithdrawal: isWithdrawn, expectedScope: scope
                        )
                    }
                    NotificationCenter.default.post(name: .participantTasksDidChange, object: nil)
                    continue
                }
                try await refreshParticipantTasks(study: study, for: session)
                try await recoverPendingOutcomes(for: study, session: session)
            } catch {
                try Task.checkCancellation()
                try validateSession(session)
                // Keep the saved snapshot and requests on an interrupted fetch. Continue with the other saved studies.
            }
        }
    }

    /// Leaves out stopped studies that hold no answers without a receipt.
    private func recoverableTaskStudies(for session: KeycloakSessionSnapshot) async throws -> [(study: SavedTaskStudy, isStopped: Bool)] {
        let saved = try await savedTaskStudies(for: session)
        guard !saved.isEmpty else {
            return []
        }
        return try await withParticipantJournal(for: session) { journal, scope, _ in
            let state = try await journal.collectionState()
            var studies: [(study: SavedTaskStudy, isStopped: Bool)] = []
            for study in saved {
                let isStopped = state.isStopped(study.enrollment)
                if isStopped, try await !journal.retainsUnacceptedTaskOutcomes(enrollment: study.enrollment, expectedScope: scope) {
                    continue
                }
                studies.append((study, isStopped))
            }
            return studies
        }
    }

    /// Outcomes recorded before the enrollment end are still sent after it. The server decides until the study closes.
    private func recoverPendingOutcomes(for study: SavedTaskStudy, session: KeycloakSessionSnapshot) async throws {
        // Rotate across foreground passes without loading multiple response bodies or changing the durable queue.
        for _ in 0..<4 {
            try Task.checkCancellation()
            let pending: TaskOutcomeCommand? = try await withParticipantJournal(for: session) { journal, scope, _ in
                prepareTaskRecovery(for: session)
                let attempted = taskRecoveryAttempts[study.enrollment, default: []]
                let pending = try await journal.pendingTaskOutcomes(
                    expectedScope: scope, enrollment: study.enrollment, excluding: attempted, limit: 1
                ).first
                if let pending {
                    taskRecoveryAttempts[study.enrollment, default: []].insert(pending.taskID)
                } else {
                    taskRecoveryAttempts.removeValue(forKey: study.enrollment)
                }
                return pending
            }
            guard let pending else {
                return
            }
            do {
                try await sendParticipantOutcome(pending, study: study.study, for: session, automatically: true)
            } catch {
                try Task.checkCancellation()
                try validateSession(session)
                // The journal retains unacknowledged commands for a later foreground pass.
            }
        }
    }

    private func prepareTaskRecovery(for session: KeycloakSessionSnapshot) {
        guard taskRecoverySession != session else {
            return
        }
        taskRecoverySession = session
        taskRecoveryAttempts.removeAll()
    }

    /// The server can have accepted a response whose reply was lost before the study closed. A response without a receipt
    /// loses its answers and stays listed as not sent. A failed lookup keeps its answers for the next foreground pass and
    /// does not hold back the other responses.
    private func recoverReceiptsAfterClosure(of study: SavedTaskStudy, session: KeycloakSessionSnapshot) async throws {
        var attempted: Set<String> = []
        while true {
            try Task.checkCancellation()
            let task: String? = try await withParticipantJournal(for: session) { journal, scope, _ in
                guard let pending = try await journal.pendingTaskOutcomes(
                    expectedScope: scope, enrollment: study.enrollment, excluding: attempted, limit: 1, afterClosure: true
                ).first else {
                    return nil
                }
                let transport = OfflineTaskTransport(client: try requireClient(for: session), scope: scope) { checked in
                    guard checked == scope else { throw ParticipantTaskRuntime.Failure.invalidAccount }
                    try await self.validateSession(session)
                }
                do {
                    if try await transport.recoverReceipt(for: pending, from: journal, afterClosure: true) == nil {
                        try validateSession(session)
                        try await journal.discardUnsentTaskOutcome(pending, expectedScope: scope)
                    }
                } catch {
                    try Task.checkCancellation()
                    try validateSession(session)
                }
                return pending.taskID
            }
            guard let task else {
                return
            }
            attempted.insert(task)
        }
    }

    /// The assignments of a stopped enrollment whose responses have no saved receipt.
    func unsentParticipantTasks(
        enrollment: UUID, for session: KeycloakSessionSnapshot
    ) async throws -> [Components.Schemas.ParticipantTaskOccurrence] {
        try await withParticipantJournal(for: session) { journal, scope, _ in
            guard try await journal.collectionState().isStopped(enrollment) else {
                return []
            }
            return try await journal.unsentTaskAssignments(enrollment: enrollment, expectedScope: scope)
        }
    }
}
