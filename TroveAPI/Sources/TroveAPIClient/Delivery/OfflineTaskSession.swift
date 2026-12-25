// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import TroveAPITypes


/// A retained device session. Its original assignment, language and start are replayed unchanged.
public struct OfflineTaskSession: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let assignment: Components.Schemas.ParticipantTaskOccurrence
    public let language: LanguageTag
    public let startedAt: Date

    public var confirmation: Operations.StartTaskSession.Input {
        .init(
            path: .init(taskId: assignment.id),
            headers: .init(ifMatch: "\"\(assignment.version)\""),
            body: .json(.init(id: id.uuidString.lowercased(), language: language, startedAt: startedAt))
        )
    }

    init(id: UUID, assignment: Components.Schemas.ParticipantTaskOccurrence, language: LanguageTag, startedAt: Date) {
        self.id = id
        self.assignment = assignment
        self.language = language
        self.startedAt = startedAt
    }
}


extension DeliveryJournal where Contract == TroveDeliveryContract {
    static func validTaskID(_ id: String) -> Bool {
        id.utf8.count == 64 && id.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    static func decodeRetainedTaskSession(_ bytes: Data, id: String, enrollment: UUID) throws -> OfflineTaskSession {
        let session = try JSONDecoder().decode(OfflineTaskSession.self, from: bytes)
        guard validTaskID(id), session.assignment.id == id, UUID(uuidString: session.assignment.enrollmentId) == enrollment else {
            throw DeliveryJournalError.corruptJournal
        }
        return session
    }

    /// Records a new session before any confirmation request. Starting the same assignment again
    /// reopens its original local session, even if the language choice or device clock has changed.
    public func beginOfflineTaskSession(
        for assignment: Components.Schemas.ParticipantTaskOccurrence,
        language: LanguageTag,
        at time: Date,
        expectedScope: DeliveryScope
    ) throws -> OfflineTaskSession {
        guard scope == expectedScope else { throw JournalError.wrongScope }
        guard Self.validTaskID(assignment.id), let enrollment = UUID(uuidString: assignment.enrollmentId) else {
            throw JournalError.invalidConfiguration
        }
        return try database.transaction {
            try checkTaskEnrollment(enrollment)
            if let retained = try readTaskSession(id: assignment.id, enrollment: enrollment) {
                return retained
            }
            // The server may already have adopted the submitted revision. An assignment of the earlier one could then not start.
            guard try pendingConsentIdentity(for: enrollment, expectedScope: expectedScope) == nil else {
                throw JournalError.consentPending
            }
            let transcoder = TroveDateTranscoder()
            let startedAt = try transcoder.decode(transcoder.encode(time))
            guard assignment.state == .assigned, assignment.version > 0,
                  assignment.administrationLanguages.contains(language.rawValue),
                  assignment.opensAt <= startedAt,
                  assignment.cutoffAt.map({ startedAt < $0 }) ?? true else {
                throw JournalError.invalidConfiguration
            }
            let session = OfflineTaskSession(id: UUID(), assignment: assignment, language: language, startedAt: startedAt)
            try database.execute(
                "INSERT INTO task_session (task_id, enrollment_id, content) VALUES (?, ?, ?)",
                [.text(assignment.id), .text(enrollment.uuidString.lowercased()), .blob(try JSONEncoder().encode(session))]
            )
            try DeliveryJournalSchema.checkByteLimit(database, maximumBytes: limits.maximumBytes)
            return session
        }
    }

    /// Reopens a session independently of the current task listing. A removal delta never
    /// rewrites the local assignment. A known withdrawal denies reopening it.
    public func offlineTaskSession(
        id: String, enrollment: UUID, expectedScope: DeliveryScope
    ) throws -> OfflineTaskSession? {
        guard scope == expectedScope else { throw JournalError.wrongScope }
        guard Self.validTaskID(id) else { throw JournalError.invalidConfiguration }
        try checkTaskEnrollment(enrollment)
        return try readTaskSession(id: id, enrollment: enrollment)
    }

    /// Lists retained sessions whose assignments may have disappeared from the server snapshot.
    public func retainedTaskAssignments(
        enrollment: UUID, expectedScope: DeliveryScope
    ) throws -> [Components.Schemas.ParticipantTaskOccurrence] {
        guard scope == expectedScope else { throw JournalError.wrongScope }
        return try database.transaction {
            try checkTaskEnrollment(enrollment)
            return try database.query(
                "SELECT task_id, content FROM task_session WHERE enrollment_id = ? ORDER BY task_id",
                [.text(enrollment.uuidString.lowercased())]
            ) { row in
                let id = try DeliverySQLite.text(row, 0)
                return try Self.decodeRetainedTaskSession(DeliverySQLite.blob(row, 1), id: id, enrollment: enrollment).assignment
            }
        }
    }

    /// Whether the assignment has a local session, also after a stop.
    public func startedTaskSession(id: String, enrollment: UUID, expectedScope: DeliveryScope) throws -> Bool {
        guard scope == expectedScope else { throw JournalError.wrongScope }
        return try readTaskSession(id: id, enrollment: enrollment) != nil
    }

    /// The started sessions without a confirmation from the server.
    func unconfirmedTaskSessions(
        enrollment: UUID, startedIn period: Range<Date>, expectedScope: DeliveryScope
    ) throws -> [OfflineTaskSession] {
        guard scope == expectedScope else { throw JournalError.wrongScope }
        return try database.query(
            """
            SELECT task_id, content FROM task_session AS s WHERE enrollment_id = ? AND NOT EXISTS (
                SELECT 1 FROM task_outcome_outbox AS o
                WHERE o.task_id = s.task_id AND o.confirmation <> zeroblob(\(DeliveryJournalSchema.taskConfirmationBytes))
            ) ORDER BY task_id
            """,
            [.text(enrollment.uuidString.lowercased())]
        ) { row in
            try Self.decodeRetainedTaskSession(DeliverySQLite.blob(row, 1), id: DeliverySQLite.text(row, 0), enrollment: enrollment)
        }
        .filter { period.contains($0.startedAt) }
    }

    func checkTaskEnrollment(_ enrollment: UUID) throws {
        guard try !collectionState().isStopped(enrollment) else { throw JournalError.sourceRevoked }
    }

    func readTaskSession(id: String, enrollment: UUID) throws -> OfflineTaskSession? {
        let row = try database.query(
            "SELECT enrollment_id, content FROM task_session WHERE task_id = ?",
            [.text(id)]
        ) { statement in
            let owner = try DeliverySQLite.text(statement, 0)
            guard owner == enrollment.uuidString.lowercased() else { throw JournalError.unknownDelivery }
            return try Self.decodeRetainedTaskSession(DeliverySQLite.blob(statement, 1), id: id, enrollment: enrollment)
        }
        return row.first
    }
}
