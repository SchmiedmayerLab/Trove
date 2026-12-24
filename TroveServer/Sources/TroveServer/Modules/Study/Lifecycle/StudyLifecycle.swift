// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit


/// The recruitment, execution and visibility state of a published study.
///
/// Recruitment, task execution and data collection are separate. Pausing stops enrollment and task work; resuming
/// restarts both without assigning or keeping work that fell due while paused. Closing data collection ends
/// recruitment, task work and the admission of collected records for good. Only a study whose data collection is
/// closed can be archived. Every change advances the version and appends one transition.
struct StudyLifecycle: Sendable, Equatable {
    enum Command: String, CaseIterable, Codable, Sendable {
        case pause
        case resume
        case closeRecruitment
        case closeDataCollection
        case archive
    }

    /// How a reader holds the state until its transaction ends.
    enum Lock {
        /// A fence: concurrent transitions wait until the fenced work commits.
        case share
        /// A transition.
        case update
    }

    struct Transition: Sendable, Equatable {
        static let schema = "study_lifecycle_transitions"

        let id: UUID
        let version: Int64
        let command: Command
        let reason: String
        let policyReference: String?
        let commandID: UUID
        let occurredAt: Date
    }

    static let schema = "study_lifecycles"
    static let paused = ServerError.conflict("The study is paused")
    static let dataCollectionClosed = ServerError(
        status: .conflict, title: "Data Collection Closed", detail: "The study has closed data collection"
    )

    let studyID: UUID
    var version: Int64
    var recruitmentClosedAt: Date?
    var pausedAt: Date?
    var dataCollectionClosedAt: Date?
    var archivedAt: Date?

    var isPaused: Bool { pausedAt != nil }
    var collectsData: Bool { dataCollectionClosedAt == nil }
    var recruits: Bool { recruitmentClosedAt == nil && pausedAt == nil && collectsData }

    /// Admission of a new enrollment.
    func requireRecruitment() throws {
        guard collectsData else { throw Self.dataCollectionClosed }
        guard recruitmentClosedAt == nil else { throw ServerError.conflict("The study has closed recruitment") }
        guard !isPaused else { throw Self.paused }
    }

    /// Starting or completing a task session.
    func requireTaskWork() throws {
        guard collectsData else { throw Self.dataCollectionClosed }
        guard !isPaused else { throw Self.paused }
    }

    /// Consent, new revisions, excusals and every other change to the study's participation.
    func requireDataCollection() throws {
        guard collectsData else { throw Self.dataCollectionClosed }
    }

    /// The state that results from `command`, or the reason it does not apply.
    func applying(_ command: Command, at instant: Date) throws -> Self {
        guard archivedAt == nil else { throw ServerError.conflict("The study is archived") }
        guard version < Int64.max else { throw ServerError.conflict("The study lifecycle version cannot advance") }
        if command == .archive {
            guard !collectsData else { throw ServerError.conflict("Close data collection before archiving the study") }
        } else {
            try requireDataCollection()
        }
        var next = try changed(by: command, at: instant)
        next.version += 1
        return next
    }

    private func changed(by command: Command, at instant: Date) throws -> Self {
        var next = self
        switch command {
        case .pause:
            guard !isPaused else { throw ServerError.conflict("The study is already paused") }
            next.pausedAt = instant
        case .resume:
            guard isPaused else { throw ServerError.conflict("The study is not paused") }
            next.pausedAt = nil
        case .closeRecruitment:
            guard recruitmentClosedAt == nil else { throw ServerError.conflict("The study has already closed recruitment") }
            next.recruitmentClosedAt = instant
        case .closeDataCollection:
            next.recruitmentClosedAt = recruitmentClosedAt ?? instant
            next.pausedAt = nil
            next.dataCollectionClosedAt = instant
        case .archive:
            next.archivedAt = instant
        }
        return next
    }
}


extension StudyLifecycle {
    private static func initial(_ studyID: UUID) -> Self {
        .init(studyID: studyID, version: 1)
    }

    /// A study gets its lifecycle row with its first publication; before that it has no participants.
    static func ensure(studyID: UUID, on database: any Database) async throws {
        guard database.inTransaction, let sql = database as? any SQLDatabase else { throw AuditError.transactionRequired }
        try await sql.raw("""
            INSERT INTO study_lifecycles (study_id, version) VALUES (\(bind: studyID), 1) ON CONFLICT (study_id) DO NOTHING
            """)
            .run()
    }

    /// Reads the state. Fences pass `.share` inside their transaction after their participant and enrollment locks;
    /// a read without a lock only reports the state.
    static func current(
        studyID: UUID, on database: any Database, lock: Lock? = .share, requireStored: Bool = false
    ) async throws -> Self {
        guard let sql = database as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
        guard lock == nil || database.inTransaction else { throw AuditError.transactionRequired }
        var suffix: SQLQueryString = ""
        if sql.dialect.name == "postgresql" {
            switch lock {
            case .share: suffix = " FOR SHARE"
            case .update: suffix = " FOR UPDATE"
            case nil: break
            }
        } else {
            if lock == .update {
                // SQLite has no row locks; acquire its writer lock before reading.
                try await sql.raw("UPDATE study_lifecycles SET version = version WHERE study_id = \(bind: studyID)").run()
            }
        }
        let query: SQLQueryString = """
            SELECT version, recruitment_closed_at, paused_at, data_collection_closed_at, archived_at
            FROM study_lifecycles WHERE study_id = \(bind: studyID)
            """
        guard let row = try await sql.raw(query + suffix).first() else {
            guard !requireStored, try await PublishedStudy.query(on: database).filter(\.$study.$id == studyID).count() == 0 else {
                throw ServerError.internalServerError("Published study lifecycle is unavailable")
            }
            return initial(studyID)
        }
        return try .init(
            studyID: studyID,
            version: row.decode(column: "version", as: Int64.self),
            recruitmentClosedAt: row.decode(column: "recruitment_closed_at", as: Date?.self),
            pausedAt: row.decode(column: "paused_at", as: Date?.self),
            dataCollectionClosedAt: row.decode(column: "data_collection_closed_at", as: Date?.self),
            archivedAt: row.decode(column: "archived_at", as: Date?.self)
        )
    }

    /// The current states of several studies, for reporting only.
    static func states(of studies: Set<UUID>, on database: any Database) async throws -> [UUID: Self] {
        var states: [UUID: Self] = [:]
        for study in studies {
            states[study] = try await current(studyID: study, on: database, lock: nil)
        }
        return states
    }

    /// Every pause, ended by its resume or by closing data collection; the current pause has no end.
    static func pauses(of lifecycle: Self, on database: any Database) async throws -> [(start: Date, end: Date?)] {
        guard let sql = database as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
        let rows = try await sql.raw("""
            SELECT command, occurred_at FROM study_lifecycle_transitions
            WHERE study_id = \(bind: lifecycle.studyID) AND command IN ('pause', 'resume', 'closeDataCollection') ORDER BY version
            """)
            .all()
        var pauses: [(start: Date, end: Date?)] = []
        var start: Date?
        for row in rows {
            let instant = try row.decode(column: "occurred_at", as: Date.self)
            if try row.decode(column: "command", as: String.self) == Command.pause.rawValue {
                start = instant
            } else if let begin = start {
                pauses.append((begin, instant))
                start = nil
            }
        }
        // A closure that bypassed the transition history still ends the pause it found.
        if let pausedAt = lifecycle.pausedAt ?? start {
            pauses.append((pausedAt, lifecycle.pausedAt == nil ? lifecycle.dataCollectionClosedAt : nil))
        }
        return pauses
    }

    /// The pauses that ended, each from its pause to the resume or data collection closure that followed it.
    static func completedPauses(studyID: UUID, on database: any Database) async throws -> [Range<Date>] {
        let lifecycle = try await current(studyID: studyID, on: database, lock: nil)
        return try await pauses(of: lifecycle, on: database).compactMap { pause in
            pause.end.flatMap { pause.start < $0 ? pause.start..<$0 : nil }
        }
    }
}
