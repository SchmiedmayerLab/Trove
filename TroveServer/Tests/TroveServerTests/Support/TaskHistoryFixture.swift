// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import FluentPostgresDriver
import FluentSQLiteDriver
import Foundation
import SQLKit
import Testing
@testable import TroveServer
import Vapor


struct TaskHistoryFixture: Sendable {
    private enum ProtectedHistory: Sendable {
        case session, assignment, consent

        var sqliteTrigger: String {
            switch self {
            case .session: "task_session_no_update"
            case .assignment: "task_assignment_no_update"
            case .consent: "enrollment_consents_no_update"
            }
        }

        /// The runtime trigger to disable. An assignment has none.
        var postgresTrigger: (table: String, name: String)? {
            switch self {
            case .session: ("task_sessions", "task_session_no_mutation")
            case .assignment: nil
            case .consent: ("enrollment_consents", "enrollment_consents_no_mutation")
            }
        }
    }

    enum Outcome: CaseIterable, Sendable {
        case completion
        case failure
        case excusal
    }

    struct Task: Sendable {
        let id: String
        let session: UUID
        let artifact: UUID

        func insert(_ outcome: Outcome, on sql: any SQLDatabase, version: Int64 = 10) async throws {
            let query: SQLQueryString
            switch outcome {
            case .completion:
                query = """
                    INSERT INTO task_completions (id, task_id, session_id, command_id, response_artifact_id, version, receipt)
                    VALUES (\(bind: UUID()), \(bind: id), \(bind: session), \(bind: UUID()), \(bind: artifact), \(bind: version), \(bind: TaskHistoryFixture.receipt))
                    """
            case .failure:
                query = """
                    INSERT INTO task_failures (id, task_id, session_id, command_id, version, receipt)
                    VALUES (\(bind: UUID()), \(bind: id), \(bind: session), \(bind: UUID()), \(bind: version), \(bind: TaskHistoryFixture.receipt))
                    """
            case .excusal:
                query = """
                    INSERT INTO task_excusals (id, task_id, version, excused_at)
                    VALUES (\(bind: UUID()), \(bind: id), \(bind: version), CURRENT_TIMESTAMP)
                    """
            }
            try await sql.raw(query).run()
        }

        func outcomeCount(on sql: any SQLDatabase) async throws -> Int {
            let row = try #require(try await sql.raw("""
                SELECT \(TaskOutcomeProjection.count) AS outcome_count
                FROM task_occurrences t \(TaskOutcomeProjection.joins) WHERE t.id = \(bind: id)
                """)
                .first())
            return try row.decode(column: "outcome_count", as: Int.self)
        }
    }

    static let receipt = #"{"synthetic":"exact receipt bytes"}"#
    let sql: any SQLDatabase
    let enrollment: UUID
    let study: UUID
    private let publication: UUID
    private let database: any Database

    static func make(on database: any Database) async throws -> Self {
        let sql = try #require(database as? any SQLDatabase)
        let group = try await GroupFixtures.createGroup(on: database)
        let study = try await StudyFixtures.createStudy(on: database, groupId: group.requireId()).requireId()
        let publication = try await PublishedStudyFixtures.createPublishedStudy(on: database, studyId: study)
        let participant = try await ParticipantFixtures.createParticipant(on: database)
        let enrollment = Enrollment(participantId: try participant.requireId(), studyId: study, currentRevision: 1)
        try await enrollment.save(on: database)
        return try .init(
            sql: sql, enrollment: enrollment.requireID(), study: study, publication: publication.requireID(), database: database
        )
    }

    /// Removes the receipt guards so a test can seed evidence that the server never writes.
    static func removeOutcomeGuards(on database: any Database) async throws {
        let sql = try #require(database as? any SQLDatabase)
        for table in ["task_completions", "task_failures", "task_excusals"] {
            if database is any PostgresDatabase {
                try await sql.raw("DROP TRIGGER task_outcome_claim ON public.\(ident: table)").run()
                try await sql.raw("DROP TRIGGER task_outcome_no_mutation ON public.\(ident: table)").run()
            } else {
                for suffix in ["_claim", "_no_update", "_no_delete", "_no_replace"] {
                    try await sql.raw("DROP TRIGGER \(ident: table + suffix)").run()
                }
            }
        }
    }

    static func checkConfirmationCannotBeRewritten(
        _ id: UUID, task: String, otherTask: String, on database: any Database
    ) async throws {
        let sql = try #require(database as? any SQLDatabase)
        let select: SQLQueryString = "SELECT id, evidence FROM task_sessions WHERE task_id = \(bind: task)"
        let before = try #require(try await sql.raw(select).first())
        let evidence = try before.decode(column: "evidence", as: String.self)
        let changed = "{}"
        let mutations: [SQLQueryString] = [
            "UPDATE task_sessions SET evidence = \(bind: changed) WHERE id = \(bind: id)",
            "UPDATE task_sessions SET id = \(bind: UUID()) WHERE id = \(bind: id)",
            "DELETE FROM task_sessions WHERE id = \(bind: id)"
        ]
        for mutation in mutations {
            await #expect {
                try await sql.raw(mutation).run()
            } throws: { isConfirmationConflict($0) }
        }
        let upsert: SQLQueryString = """
            INSERT INTO task_sessions (id, task_id, evidence) VALUES (\(bind: id), \(bind: task), \(bind: changed))
            ON CONFLICT (id) DO UPDATE SET evidence = excluded.evidence RETURNING id
            """
        if database is any PostgresDatabase {
            await #expect {
                try await sql.raw(upsert).run()
            } throws: { isConfirmationConflict($0) }
        } else {
            #expect(try await sql.raw(upsert).all().isEmpty)
            for (replacementID, replacementTask) in [(UUID(), task), (id, otherTask)] {
                let replaced = try await sql.raw("""
                    INSERT OR REPLACE INTO task_sessions (id, task_id, evidence)
                    VALUES (\(bind: replacementID), \(bind: replacementTask), \(bind: changed)) RETURNING id
                    """)
                    .first()
                #expect(replaced == nil)
            }
        }
        let reused = try await sql.raw("""
            INSERT INTO task_sessions (id, task_id, evidence) VALUES (\(bind: id), \(bind: otherTask), \(bind: changed))
            ON CONFLICT (id) DO NOTHING RETURNING id
            """)
            .first()
        #expect(reused == nil)
        let after = try #require(try await sql.raw(select).first())
        #expect(try after.decode(column: "id", as: UUID.self) == id)
        #expect(try after.decode(column: "evidence", as: String.self) == evidence)
    }

    private static func isConfirmationConflict(_ error: any Error) -> Bool {
        if let postgres = (error as? PSQLError)?.serverInfo {
            return postgres[.sqlState] == "23514" && postgres[.message] == "Task confirmation is immutable"
        }
        return (error as? SQLiteError)?.message == "Task confirmation is immutable"
    }

    static func isOutcomeConflict(_ error: any Error) -> Bool {
        if let postgres = (error as? PSQLError)?.serverInfo {
            return postgres[.sqlState] == "23505" && postgres[.constraintName] == "task_outcome_claims_pkey"
        }
        return (error as? SQLiteError)?.message == "Task already has a terminal outcome"
    }

    static func isInvalidationConflict(_ error: any Error) -> Bool {
        if let postgres = (error as? PSQLError)?.serverInfo {
            return postgres[.sqlState] == "23514" && postgres[.message] == "Task invalidation is write-once"
        }
        return (error as? SQLiteError)?.message == "Task invalidation is write-once"
    }

    static func checkDirectWrites(on database: any Database) async throws {
        let fixture = try await make(on: database)
        for (index, winner) in Outcome.allCases.enumerated() {
            let task = try await fixture.insertTask(version: index + 1)
            try await task.insert(winner, on: fixture.sql)
            for competitor in Outcome.allCases where competitor != winner {
                await #expect {
                    try await task.insert(competitor, on: fixture.sql)
                } throws: { isOutcomeConflict($0) }
            }
            #expect(try await task.outcomeCount(on: fixture.sql) == 1)
        }

        let revision = try await fixture.insertTask(version: 4)
        let closure = try await fixture.insertTask(version: 5)
        try await fixture.checkInvalidation(revision.id, version: 11, forbiddenVersion: "12")
        try await fixture.checkInvalidation(closure.id, version: nil, forbiddenVersion: "13")
    }

    func insertTask(version: Int, withSession: Bool = true) async throws -> Task {
        let artifact = try await RetainedRecordFixtures.artifact(
            on: database, ownerID: enrollment, studyID: study, purpose: .taskResponse, bytes: Data(UUID().uuidString.utf8)
        )
        let task = Task(id: UUID().uuidString, session: UUID(), artifact: artifact.id)
        try await sql.raw("""
            INSERT INTO task_occurrences (id, enrollment_id, publication_id, due_at, assigned_version, assigned_at, projection)
            VALUES (\(bind: task.id), \(bind: enrollment), \(bind: publication), CURRENT_TIMESTAMP, \(bind: version), CURRENT_TIMESTAMP, '{}')
            """)
            .run()
        if withSession {
            try await sql.raw("""
                INSERT INTO task_sessions (id, task_id, evidence) VALUES (\(bind: task.session), \(bind: task.id), '{}')
                """)
                .run()
        }
        return task
    }

    private func checkInvalidation(_ id: String, version: Int64?, forbiddenVersion: SQLQueryString) async throws {
        let timestamp = Date(timeIntervalSince1970: 1_800_000_000)
        try await sql.raw("""
            UPDATE task_occurrences SET invalidated_at = \(bind: timestamp), invalidated_version = \(bind: version) WHERE id = \(bind: id)
            """)
            .run()
        for change: SQLQueryString in [
            "invalidated_at = NULL, invalidated_version = NULL",
            "invalidated_at = \(bind: timestamp.addingTimeInterval(1))",
            "invalidated_version = \(forbiddenVersion)"
        ] {
            await #expect {
                try await sql.raw("UPDATE task_occurrences SET \(change) WHERE id = \(bind: id)").run()
            } throws: { Self.isInvalidationConflict($0) }
        }
        let row = try #require(try await sql.raw("""
            SELECT invalidated_version, invalidated_at FROM task_occurrences WHERE id = \(bind: id)
            """)
            .first())
        #expect(try row.decode(column: "invalidated_version", as: Int64?.self) == version)
        #expect(try row.decode(column: "invalidated_at", as: Date.self) == timestamp)
    }
}


extension TaskHistoryFixture {
    /// Injects corrupt evidence in a disposable test database and restores its immutability guard before commit.
    static func corruptSession(on database: any Database, update: SQLQueryString) async throws {
        try await corrupt(.session, on: database, update: update)
    }

    /// Moves the latest consent, as if the server that accepted it had a clock that is behind.
    static func backdateLatestConsent(of enrollment: UUID, to time: Date, on database: any Database) async throws {
        try await corrupt(.consent, on: database, update: """
            UPDATE enrollment_consents SET created_at = \(bind: time) WHERE enrollment_id = \(bind: enrollment)
                AND revision = (SELECT MAX(revision) FROM enrollment_consents WHERE enrollment_id = \(bind: enrollment))
            """)
    }

    /// Injects corrupt assignment data in a disposable test database.
    static func corruptAssignment(on database: any Database, update: SQLQueryString) async throws {
        try await corrupt(.assignment, on: database, update: update)
    }

    private static func corrupt(_ history: ProtectedHistory, on database: any Database, update: SQLQueryString) async throws {
        try await database.transaction { transaction in
            let sql = try #require(transaction as? any SQLDatabase)
            if transaction is any PostgresDatabase {
                if let trigger = history.postgresTrigger {
                    try await sql.raw("ALTER TABLE public.\(ident: trigger.table) DISABLE TRIGGER \(ident: trigger.name)").run()
                }
                try await sql.raw(update).run()
                if let trigger = history.postgresTrigger {
                    try await sql.raw("ALTER TABLE public.\(ident: trigger.table) ENABLE TRIGGER \(ident: trigger.name)").run()
                }
            } else {
                try #require(transaction is any SQLiteDatabase)
                let trigger = history.sqliteTrigger
                let row = try #require(try await sql.raw("SELECT sql FROM sqlite_master WHERE type = 'trigger' AND name = \(bind: trigger)").first())
                let definition = try row.decode(column: "sql", as: String.self)
                try await sql.raw("DROP TRIGGER \(ident: trigger)").run()
                try await sql.raw(update).run()
                try await sql.raw("\(unsafeRaw: definition)").run()
            }
        }
    }
}
