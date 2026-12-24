// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit
import TroveAPITypes


/// Private sequential index shared by archive rendering and the ready transaction.
/// The writer, renderer and ready transaction use it in order without overlapping.
final class StudyExportRecordIndex: Sendable {
    struct Original: Codable, Sendable {
        let component: UUID
        let byteCount: Int
    }

    struct Entry: Codable {
        let member: Components.Schemas.FrozenExportMember
        /// Byte counts of each output's encoded revision array in the revision spool.
        var revisionBytes: [Int] = []
        var originals: [Original] = []
        var descriptors: StudyExportFHIRIndex.Member?
        var payloadEnd: UInt64 = 0
    }

    let records: StudyExportIndexSpool<Entry>

    init() throws {
        records = try StudyExportIndexSpool()
    }

    func append(_ entry: Entry) throws {
        try records.append(entry)
    }

    /// The deferred reference to the ready export is checked at commit, so the caller must hold the transaction.
    private func beginBuild(_ lease: StudyExportExecution.Lease, on sql: any SQLDatabase) async throws -> StudyExportExecution {
        guard (sql as? any Database)?.inTransaction == true else { throw AuditError.transactionRequired }
        let execution = StudyExportExecution(sql: sql)
        guard try await execution.renew(lease) else { throw ServerError.conflict("Export execution lease expired or was replaced") }
        try await sql.raw("""
            INSERT INTO study_export_index_builds (job_id, attempt_id) VALUES (\(bind: lease.jobID), \(bind: lease.attemptID))
            """)
            .run()
        return execution
    }

    func insert(count: Int, under lease: StudyExportExecution.Lease, on sql: any SQLDatabase) async throws {
        let execution = try await beginBuild(lease, on: sql)
        _ = try records.rewind()
        let encoder = JSONEncoder()
        // Match the compact API JSON. Members and their outputs contain no Date fields.
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let clock = ContinuousClock()
        var renewAfter = clock.now + .seconds(30)
        var batch: SQLQueryString = ""
        var batchRows = 0
        var batchBytes = 0
        for ordinal in 0..<count {
            try Task.checkCancellation()
            // The first renewal acquired this job's write lock until the transaction ends.
            if clock.now >= renewAfter {
                guard try await execution.renew(lease) else { throw ServerError.conflict("Export execution lease expired or was replaced") }
                renewAfter = clock.now + .seconds(30)
            }
            guard let entry = try records.next(), entry.member.line == ordinal + 1 else { throw ServerError.unexpectedError }
            let member = try encoder.encode(entry.member)
            if batchRows > 0 && (batchRows == 64 || member.count > 1_048_576 - batchBytes) {
                try await insertBatch(batch, on: sql)
                batch = ""
                batchRows = 0
                batchBytes = 0
            }
            if batchRows > 0 { batch += ", " }
            batch += "(\(bind: lease.jobID), \(bind: entry.member.line), \(bind: member))"
            batchRows += 1
            batchBytes += member.count
        }
        guard try records.next() == nil else { throw ServerError.unexpectedError }
        if batchRows > 0 {
            try await insertBatch(batch, on: sql)
        }
        try Task.checkCancellation()
        // Give the final ordinal scan a fresh lease on the same locked execution.
        guard try await execution.renew(lease) else { throw ServerError.conflict("Export execution lease expired or was replaced") }
    }

    private func insertBatch(_ values: SQLQueryString, on sql: any SQLDatabase) async throws {
        try await sql.raw("INSERT INTO study_export_file_members (job_id, ordinal, member) VALUES \(values)").run()
    }
}
