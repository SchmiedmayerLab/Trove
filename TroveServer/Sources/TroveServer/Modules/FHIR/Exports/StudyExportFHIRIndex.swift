// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import FluentSQLiteDriver
import Foundation
import SQLKit


/// Descriptors follow the payload spool order. Each member's references live in its own
/// private, disk-backed SQLite database while that member is rendered.
typealias StudyExportFHIRIndex = StudyExportIndexSpool<StudyExportFHIRResources.Entry>


extension StudyExportFHIRIndex {
    /// The writer's descriptor count and end offset for one member. The member starts where the previous one ended.
    struct Member: Codable, Sendable {
        let count: UInt64
        let end: UInt64
    }

    struct References: Sendable {
        private let sql: any SQLDatabase

        nonisolated(nonsending) static func with(
            _ descriptors: StudyExportFHIRIndex, member: Member, payloadBytes: UInt64, body: (References) async throws -> Void
        ) async throws {
            try Task.checkCancellation()
            let start = try descriptors.offset()
            guard start <= member.end else { throw ServerError.unexpectedError }
            let connection = try await SQLiteConnection.open(storage: .file(path: ""))
            let sql = connection.sql(queryLogLevel: nil)
            do {
                try await sql.raw("PRAGMA cache_size = -256").run()
                try await sql.raw("PRAGMA journal_mode = OFF").run()
                // Two addresses with one relative target would make that target ambiguous, so both columns are unique.
                try await sql.raw("CREATE TABLE refs (address TEXT PRIMARY KEY, target TEXT NOT NULL UNIQUE) WITHOUT ROWID").run()
                let references = References(sql: sql)
                try await references.load(from: descriptors, member: member, payloadBytes: payloadBytes)
                try descriptors.seek(to: start)
                try await body(references)
                try Task.checkCancellation()
            } catch {
                try? await connection.close().get()
                throw error
            }
            try await connection.close().get()
        }

        private func load(from descriptors: StudyExportFHIRIndex, member: Member, payloadBytes: UInt64) async throws {
            var remaining = member.count
            var bytesLeft = payloadBytes
            while remaining > 0 {
                try Task.checkCancellation()
                var values: SQLQueryString = ""
                let batch = Int(min(remaining, 64))
                for index in 0..<batch {
                    guard let entry = try descriptors.next(through: member.end), entry.byteCount > 0,
                          UInt64(entry.byteCount) <= bytesLeft else { throw ServerError.unexpectedError }
                    bytesLeft -= UInt64(entry.byteCount)
                    if index > 0 { values += ", " }
                    values += "(\(bind: entry.address), \(bind: entry.target))"
                }
                let inserted = try await sql.raw("INSERT OR IGNORE INTO refs VALUES \(values) RETURNING 1").all()
                guard inserted.count == batch else { throw FHIRValidationClient.invalid }
                remaining -= UInt64(batch)
            }
            guard bytesLeft == 0, try descriptors.offset() == member.end else {
                throw ServerError.unexpectedError
            }
        }

        func target(for address: String) async throws -> String? {
            try await sql.raw("SELECT target FROM refs WHERE address = \(bind: address)")
                .first()?
                .decode(column: "target", as: String.self)
        }
    }
}


extension StudyExportFHIRResources.Entry {
    /// Checks that the payload lies between the file's offset and `end` before any of it is read.
    func requirePayload(in file: FileHandle, through end: UInt64) throws {
        let start = try file.offset()
        guard byteCount > 0, start <= end, UInt64(byteCount) <= end - start else { throw ServerError.unexpectedError }
    }
}
