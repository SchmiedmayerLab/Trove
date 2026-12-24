//
// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT
//

import Foundation
import TroveAPIClient


extension TroveAPIModule {
    func hasPendingConsent(enrollment: UUID, for session: KeycloakSessionSnapshot) async throws -> Bool {
        try await withOptionalParticipantJournal(for: session, create: false) { journal, scope, _ in
            try await journal.pendingConsentIdentity(for: enrollment, expectedScope: scope) != nil
        } ?? false
    }

    func pendingConsent(enrollment: UUID, for session: KeycloakSessionSnapshot) async throws -> PendingConsentCommand? {
        try await withOptionalParticipantJournal(for: session, create: false) { journal, scope, _ in
            try await journal.pendingConsent(for: enrollment, expectedScope: scope)
        }.flatMap { $0 }
    }

    func stageConsent(_ command: PendingConsentCommand, for session: KeycloakSessionSnapshot) async throws {
        try await withParticipantJournal(for: session) { journal, scope, _ in
            try await journal.stageConsent(command, expectedScope: scope)
        }
        NotificationCenter.default.post(name: .participantTasksDidChange, object: nil)
    }

    func startedTaskDelay(before command: PendingConsentCommand, for session: KeycloakSessionSnapshot) async throws -> TimeInterval? {
        try await withParticipantJournal(for: session) { journal, scope, _ in
            let transport = OfflineTaskTransport(client: try requireClient(for: session), scope: scope) { checked in
                guard checked == scope else { throw DeliveryJournalError.wrongScope }
                try await self.validateSession(session)
            }
            return try await transport.startedTaskDelay(
                enrollment: command.evidence.enrollmentID, study: command.evidence.studyID, from: journal, at: Date()
            )
        }
    }

    // Seed foreground recovery before clearing the command. A crash at either write leaves the
    // exact command or a saved task study that can fetch and reconcile its reminders.
    func resolveConsent(
        _ command: PendingConsentCommand, receipt: Components.Schemas.ConsentRecordResponse?, for session: KeycloakSessionSnapshot
    ) async throws {
        let study = SavedTaskStudy(study: command.evidence.studyID, enrollment: command.evidence.enrollmentID, title: command.evidence.studyTitle)
        let needsRefresh = try await withParticipantJournal(for: session) { journal, scope, root in
            let commandID = command.evidence.commandID
            guard try await journal.pendingConsentIdentity(for: study.enrollment, expectedScope: scope) == commandID else {
                throw ConsentFailure.outcomeUnknown
            }
            var needsRefresh = false
            if let receipt {
                guard command.validates(receipt) else { throw ConsentFailure.outcomeUnknown }
                if try await !journal.collectionState().isStopped(study.enrollment) {
                    try validateSession(session)
                    try invalidateTaskSnapshot(study: study, after: receipt, scope: scope, root: root)
                    needsRefresh = true
                }
            }
            try validateSession(session)
            try await journal.clearPendingConsent(
                enrollment: study.enrollment, commandID: commandID, expectedScope: scope
            )
            return needsRefresh
        }
        NotificationCenter.default.post(name: .participantTasksDidChange, object: nil)
        if needsRefresh {
            try? await reconcileParticipantTaskReminders(for: session)
            try? await refreshParticipantTasks(study: study, for: session)
        }
    }
}
