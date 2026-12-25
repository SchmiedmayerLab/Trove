// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import FluentSQLiteDriver
import Foundation
import SQLKit


extension StudyExportCaptureStore {
    struct Replay: Sendable {
        private let sql: any SQLDatabase

        nonisolated(nonsending) static func with(_ body: (Replay) async throws -> Void) async throws {
            // An empty SQLite filename creates a private temporary database that SQLite deletes on close.
            let connection = try await SQLiteConnection.open(storage: .file(path: ""))
            let sql = connection.sql(queryLogLevel: nil)
            do {
                try await sql.raw("PRAGMA temp_store = FILE").run()
                try await sql.raw("PRAGMA cache_size = -256").run()
                // This index is discarded on any error, so it needs no rollback journal.
                try await sql.raw("PRAGMA journal_mode = OFF").run()
                try await sql.raw("""
                    CREATE TABLE enrollment_ends (enrollment TEXT PRIMARY KEY, captured_end REAL) WITHOUT ROWID
                    """)
                    .run()
                try await sql.raw("""
                    CREATE TABLE task_responses (occurrence TEXT PRIMARY KEY, membership BLOB NOT NULL) WITHOUT ROWID
                    """)
                    .run()
                try await body(Replay(sql: sql))
            } catch {
                // The future overload submits cleanup even when the replay task is cancelled.
                try? await connection.close().get()
                throw error
            }
            try await connection.close().get()
        }

        func validateEnds(_ page: [(enrollment: UUID, end: Date?)]) async throws {
            guard !page.isEmpty else {
                return
            }
            var values: SQLQueryString = ""
            for (index, entry) in page.enumerated() {
                if index > 0 { values += ", " }
                values += "(\(bind: entry.enrollment), \(bind: entry.end?.timeIntervalSinceReferenceDate))"
            }
            // IS compares the decoded seconds exactly and also treats two missing ends as equal.
            // A mismatch returns no row, including between two entries in this same page.
            let matches = try await sql.raw("""
                INSERT INTO enrollment_ends (enrollment, captured_end) VALUES \(values)
                ON CONFLICT (enrollment) DO UPDATE SET captured_end = excluded.captured_end
                WHERE enrollment_ends.captured_end IS excluded.captured_end
                RETURNING 1
                """)
                .all()
            guard matches.count == page.count else { throw ServerError.unexpectedError }
        }

        /// Store only completion evidence that already passed frozen task authorization.
        func rememberTaskResponses(_ tasks: [TaskExportMember]) async throws {
            let completed = tasks.compactMap(FrozenTaskObservationLineage.Membership.init(task:))
            guard !completed.isEmpty else {
                return
            }
            var values: SQLQueryString = ""
            let encoder = JSONEncoder()
            for (index, member) in completed.enumerated() {
                if index > 0 { values += ", " }
                values += "(\(bind: member.occurrence), \(bind: try encoder.encode(member)))"
            }
            try await sql.raw("INSERT INTO task_responses (occurrence, membership) VALUES \(values)").run()
        }

        func authorizeTaskResponse(_ origin: FrozenTaskObservationLineage) async throws -> FrozenTaskObservationLineage {
            let row = try await sql.raw("""
                SELECT membership FROM task_responses WHERE occurrence = \(bind: origin.membership.occurrence)
                """)
                .first()
            let member = try row.map {
                try JSONDecoder().decode(FrozenTaskObservationLineage.Membership.self, from: $0.decode(column: "membership", as: Data.self))
            }
            return try origin.authorizingResponse(member)
        }

        /// Pages only the enrollments encountered by this replay, in stable identifier order.
        nonisolated(nonsending) func forEachEnrollment(_ visit: (UUID, Date?) throws -> Void) async throws {
            let limit = 64
            var after: UUID?
            repeat {
                try _Concurrency.Task.checkCancellation()
                let filter: SQLQueryString = after.map { "WHERE enrollment > \(bind: $0)" } ?? ""
                let rows = try await sql.raw("""
                    SELECT enrollment, captured_end FROM enrollment_ends
                    \(filter) ORDER BY enrollment LIMIT \(bind: limit)
                    """)
                    .all()
                for row in rows {
                    let id = try row.decode(column: "enrollment", as: UUID.self)
                    let end = try row.decode(column: "captured_end", as: Double?.self)
                    try visit(id, end.map(Date.init(timeIntervalSinceReferenceDate:)))
                    after = id
                }
                if rows.count < limit {
                    return
                }
            } while true
        }
    }
}
