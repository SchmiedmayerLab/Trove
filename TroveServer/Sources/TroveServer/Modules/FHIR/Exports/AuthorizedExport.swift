// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import OpenAPIRuntime
import SQLKit
import TroveAPIServer


/// Validates immutable ready-job fields against a trusted capture header. Both
/// live authorization and closed recovery can validate this record without
/// making a recovered record an authorized export or granting access to it.
struct StudyExportReadyRecord: Sendable {
    let manifest: Components.Schemas.FrozenExport
    private let jobID: UUID

    init(snapshot: ExportMembership.Header, manifestData: Data, recordCount: Int) throws {
        var result = try JSONDecoder().decode(Components.Schemas.FrozenExport.self, from: manifestData)
        guard UUID(uuidString: result.id) == snapshot.id, UUID(uuidString: result.studyId) == snapshot.studyID,
              result.status == .ready, result.sha256 != nil, result.recordCount == recordCount,
              try result.scope.map({ try ExportScope.sameSelection($0, snapshot.scope) }) == true else {
            throw ServerError.unexpectedError
        }
        result.scope = snapshot.scope
        manifest = result
        jobID = snapshot.id
    }

    func archiveDescriptor(persisted: Data, attemptID: UUID) throws -> StudyExportArchiveStorage.Descriptor {
        guard let bytes = manifest.byteCount, let byteCount = UInt64(exactly: bytes) else {
            throw ServerError.conflict("Export requires execution")
        }
        let descriptor = try JSONDecoder().decode(StudyExportArchiveStorage.Descriptor.self, from: persisted)
        guard descriptor.scope.jobID == jobID, descriptor.scope.attemptID == attemptID else {
            throw ServerError.internalServerError("Stored export descriptor mismatch")
        }
        try descriptor.requireContent(byteCount: byteCount, sha256: manifest.sha256)
        return descriptor
    }
}


struct AuthorizedExport: Sendable {
    enum PageFailure: Error {
        case memberExceedsBudget
    }

    let snapshot: ExportMembership.Header
    let outputCount: Int
    let study: Study
    let sql: any SQLDatabase
    let pageBytes: Int

    func manifest() async throws -> Components.Schemas.FrozenExport {
        guard let row = try await sql.raw("SELECT manifest, record_count FROM study_export_files WHERE id = \(bind: snapshot.id)").first() else {
            var pending = snapshot.manifest(outputCount: outputCount)
            pending.preparation = try await StudyExportDispatch(sql: sql).preparation(for: snapshot.id)
            return pending
        }
        return try StudyExportReadyRecord(
            snapshot: snapshot,
            manifestData: row.decode(column: "manifest", as: Data.self),
            recordCount: row.decode(column: "record_count", as: Int.self)
        ).manifest
    }

    func page(offset: Int, limit: Int) async throws -> Components.Schemas.FrozenExportPage {
        guard offset >= 0, (1...100).contains(limit) else { throw ServerError.badRequest("Invalid export page") }
        guard let row = try await sql.raw("SELECT record_count FROM study_export_files WHERE id = \(bind: snapshot.id)").first() else {
            throw ServerError.conflict("Export requires execution")
        }
        let count = try row.decode(column: "record_count", as: Int.self)
        guard offset <= count else { throw ServerError.badRequest("Invalid export offset") }
        let end = offset + min(limit, count - offset)
        let exportID = snapshot.id.uuidString
        let emptyPage = Components.Schemas.FrozenExportPage(exportId: exportID, members: [])
        if offset == count {
            return emptyPage
        }

        let envelope = try JSONEncoder().encode(emptyPage).count
        // Count the continuation key and decimal digits only when there are members left.
        let continuation = ",\"nextOffset\":".utf8.count
        let rows = try await sql.raw("""
            WITH candidates AS (
                SELECT ordinal, SUM(length(member) + 1) OVER (ORDER BY ordinal) AS member_bytes
                FROM study_export_file_members
                WHERE job_id = \(bind: snapshot.id) AND ordinal > \(bind: offset) AND ordinal <= \(bind: end)
            ), boundary AS (
                SELECT MAX(ordinal) AS last_ordinal FROM candidates
                WHERE member_bytes + \(bind: envelope - 1) + CASE WHEN ordinal < \(bind: count)
                    THEN \(bind: continuation) + length(CAST(ordinal AS text)) ELSE 0 END <= \(bind: pageBytes)
            )
            SELECT ordinal, member FROM study_export_file_members
            WHERE job_id = \(bind: snapshot.id) AND ordinal > \(bind: offset) AND ordinal <= (SELECT last_ordinal FROM boundary)
            ORDER BY ordinal
            """)
            .all()
        guard !rows.isEmpty else { throw PageFailure.memberExceedsBudget }
        let decoder = JSONDecoder()
        let members = try rows.enumerated().map { position, row in
            let ordinal = try row.decode(column: "ordinal", as: Int.self)
            let bytes = try row.decode(column: "member", as: Data.self)
            let member = try decoder.decode(Components.Schemas.FrozenExportMember.self, from: bytes)
            guard ordinal == offset + position + 1, member.line == ordinal else { throw ServerError.unexpectedError }
            return member
        }
        let next = offset + members.count
        return .init(exportId: exportID, members: members, nextOffset: next < count ? next : nil)
    }

    func archiveDescriptor() async throws -> StudyExportArchiveStorage.Descriptor {
        guard let row = try await sql.raw("""
            SELECT manifest, record_count, attempt_id, content_descriptor
            FROM study_export_files WHERE id = \(bind: snapshot.id)
            """)
            .first() else {
            throw ServerError.conflict("Export requires execution")
        }
        let ready = try StudyExportReadyRecord(
            snapshot: snapshot,
            manifestData: row.decode(column: "manifest", as: Data.self),
            recordCount: row.decode(column: "record_count", as: Int.self)
        )
        return try ready.archiveDescriptor(
            persisted: row.decode(column: "content_descriptor", as: Data.self), attemptID: row.decode(column: "attempt_id", as: UUID.self)
        )
    }
}
