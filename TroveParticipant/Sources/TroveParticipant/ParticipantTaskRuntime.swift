// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import TroveAPIClient
import TroveAPITypes


/// Opens the published bytes and a durable device session under one authenticated account.
public struct ParticipantTaskRuntime: Sendable {
    public struct Instrument: Sendable {
        public let studyID: UUID
        public let session: OfflineTaskSession
        public let questionnaire: Data
    }

    public enum Failure: Error, Equatable, Sendable {
        case invalidAccount
        case invalidAssignment
        case questionnaireNotInstalled
    }

    private let store: StudyBundleStore
    private let journal: EventDeliveryJournal
    private let scope: DeliveryScope
    private let account: StudyBundleStore.Account

    public init(store: StudyBundleStore, journal: EventDeliveryJournal, scope: DeliveryScope) throws {
        guard journal.scope == scope, let issuer = URL(string: scope.issuer),
              issuer.scheme != nil, issuer.host() != nil, !scope.subject.isEmpty else {
            throw Failure.invalidAccount
        }
        self.store = store
        self.journal = journal
        self.scope = scope
        account = StudyBundleStore.Account(issuer: issuer, subject: scope.subject)
    }

    /// Opens an already-installed assignment. An existing session keeps its original
    /// assignment, start time and language even if the current listing has changed.
    public func open(
        _ assignment: Components.Schemas.ParticipantTaskOccurrence,
        study: UUID,
        language: LanguageTag,
        at time: Date
    ) async throws -> Instrument {
        guard let enrollment = UUID(uuidString: assignment.enrollmentId) else { throw Failure.invalidAssignment }
        if let retained = try await resume(taskID: assignment.id, enrollment: enrollment, study: study) {
            return retained
        }
        let bytes = try questionnaire(for: assignment, study: study)
        let retained = try await journal.beginOfflineTaskSession(for: assignment, language: language, at: time, expectedScope: scope)
        // Another local caller may have won the start. Use the instrument of the actual winner.
        return try Instrument(
            studyID: study,
            session: retained,
            questionnaire: retained.assignment == assignment ? bytes : questionnaire(for: retained.assignment, study: study)
        )
    }

    /// Restores an in-flight session even when the assignment is absent from the current listing.
    public func resume(taskID: String, enrollment: UUID, study: UUID) async throws -> Instrument? {
        guard let session = try await journal.offlineTaskSession(id: taskID, enrollment: enrollment, expectedScope: scope) else {
            return nil
        }
        return try Instrument(studyID: study, session: session, questionnaire: questionnaire(for: session.assignment, study: study))
    }

    /// Saves a response or failure locally before the app schedules its upload.
    @discardableResult
    public func stage(_ payload: TaskOutcomeCommand.Payload, for instrument: Instrument, command: UUID) async throws -> TaskOutcomeCommand {
        try await journal.stageTaskOutcome(payload, for: instrument.session, idempotencyKey: command, expectedScope: scope)
    }

    private func questionnaire(for assignment: Components.Schemas.ParticipantTaskOccurrence, study: UUID) throws -> Data {
        guard let revision = UInt(exactly: assignment.revision) else { throw Failure.invalidAssignment }
        let pin = try StudyBundleStore.Acknowledgment(studyID: study, revision: revision, bundleSHA256: assignment.bundleSha256)
        guard let bytes = try store.taskQuestionnaire(for: assignment, account: account, acknowledgment: pin) else {
            throw Failure.questionnaireNotInstalled
        }
        return bytes
    }
}
