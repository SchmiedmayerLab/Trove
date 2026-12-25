// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import OpenAPIRuntime
import SQLKit
import TroveAPIServer


extension StudyService {
    func studyExportManifest(studyID: UUID, id: UUID) async throws -> Components.Schemas.FrozenExport {
        try await exportTransaction(studyID: studyID, checkLiveBeforeRead: true) { actor, database, sql, _ in
            let store = StudyExportCaptureStore(sql: sql)
            let receipt = try await store.receipt(studyID: studyID, id: id)
            let preparation = try await StudyExportDispatch(sql: sql).preparation(for: id)
            let ready = try await sql.raw("SELECT 1 FROM study_export_files WHERE id = \(bind: id)").first()
            let awaitingPublication = preparation != .awaiting && ready == nil
            let study: Study
            let manifest: Components.Schemas.FrozenExport
            if awaitingPublication {
                // A dispatched capture already sealed its count. Polling discloses its status and capture metadata.
                study = try await self.lockExportOwners(receipt.header, on: database)
                var pending = receipt.header.manifest(outputCount: receipt.outputCount)
                pending.preparation = preparation
                manifest = pending
            } else {
                let job = try await self.authorizeExport(receipt, actor: actor, on: database, sql: sql)
                study = job.study
                manifest = try await job.manifest()
            }
            let live = try await self.liveExportActor(study, actor: actor, on: database)
            try await Self.exportAudit(.exportDisclosure, snapshot: receipt.header, actor: live, study: study, part: "manifest", on: database)
            return manifest
        }
    }

    private func lockExportOwners(_ header: ExportMembership.Header, on database: any Database) async throws -> Study {
        try await StudyDataQuery(database: database).lockFrozenOwners(header, scope: ExportScope(header.scope))
        return try await repository.studyForDisclosure(id: header.studyID, on: database)
    }

    func withStudyExport<Value: Sendable>(
        studyID: UUID,
        id: UUID,
        part: String?,
        commit: (@Sendable (AuthorizedExport) async throws -> Void)? = nil,
        read: @escaping @Sendable (AuthorizedExport) async throws -> Value
    ) async throws -> Value {
        try await exportTransaction(studyID: studyID, checkLiveBeforeRead: true, readCommitted: commit != nil) { actor, database, sql, _ in
            let job = try await self.loadExport(studyID: studyID, id: id, actor: actor, on: database, sql: sql)
            let value = try await read(job)
            let live = try await self.liveExportActor(job.study, actor: actor, on: database)
            try await commit?(job)
            if let part {
                try await Self.exportAudit(.exportDisclosure, snapshot: job.snapshot, actor: live, study: job.study, part: part, on: database)
            }
            return value
        }
    }

    func downloadStudyExport(studyID: UUID, id: UUID) async throws -> HTTPBody {
        let actor = try AuthContext.checkIsResearcher()
        return try await withStudyExport(studyID: studyID, id: id, part: "download") { job in
            let descriptor = try await job.archiveDescriptor()
            return try self.authorizedArchiveDownload(descriptor, job: job, actor: actor)
        }
    }

    func authorizedArchiveDownload(
        _ descriptor: StudyExportArchiveStorage.Descriptor, job: AuthorizedExport, actor: AuthContext
    ) throws -> HTTPBody {
        let studyID = job.snapshot.studyID
        let id = job.snapshot.id
        return try descriptor.download(from: exportStorage) {
            try await self.authorizeArchiveSegment(studyID: studyID, id: id, actor: actor)
        }
    }

    func authorizeArchiveSegment(studyID: UUID, id: UUID, actor: AuthContext) async throws {
        // This transaction belongs to body iteration. The HTTP request's disclosure transaction has already committed.
        try await repository.database.transaction { database in
            guard let sql = database as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
            let receipt = try await StudyExportCaptureStore(sql: sql).receipt(studyID: studyID, id: id)
            let study = try await self.lockExportOwners(receipt.header, on: database)
            _ = try await self.liveExportActor(study, actor: actor, on: database)
        }
    }
}
