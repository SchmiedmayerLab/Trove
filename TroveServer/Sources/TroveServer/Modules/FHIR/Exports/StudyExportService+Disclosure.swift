// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import AsyncKit
import Fluent
import Foundation
import OpenAPIRuntime
import SQLKit
import Synchronization
import TroveAPIServer


private final class ArchiveRetractionCheckpoint: Sendable {
    let count: Mutex<Int64>

    init(_ count: Int64) {
        self.count = Mutex(count)
    }
}


extension StudyService {
    private static func tombstoneCount(on sql: any SQLDatabase) async throws -> Int64 {
        // Retractions are append-only. Count all of them so a reversal and a new tombstone
        // cannot cancel out in the change detector. The exact check accounts for reversals.
        guard let row = try await sql.raw("SELECT COUNT(*) AS count FROM clinical_record_retractions").first() else {
            throw ServerError.unexpectedError
        }
        return try row.decode(column: "count", as: Int64.self)
    }

    // swiftlint:disable:next function_parameter_count
    static func exportAudit(
        _ action: AuditEvent.Action,
        snapshot: ExportMembership.Header,
        actor: AuthContext,
        study: Study,
        part: String?,
        on database: any Database
    ) async throws {
        let version = try action == .exportCreated ? ExportScope.auditVersion(snapshot.scope) : part
        let event = AuditEvent(
            context: actor.auditContext,
            action: action,
            scope: .study(studyID: snapshot.studyID, groupID: study.$group.id),
            target: .init(id: snapshot.id, version: version)
        )
        if action.isDisclosure {
            try await AuditRepository.recordDisclosureIntent(event, on: database)
        } else {
            try await AuditRepository.recordMutation(event, on: database)
        }
    }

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
        try await StudyDataQuery(database: database).checkFrozenOwners(header, scope: ExportScope(header.scope), locking: true)
        // A publication holds the study row until it has checked every record. The status stays readable meanwhile:
        // the study keeps its group, and a study with an export is never deleted.
        return try await exportStudy(header.studyID, on: database)
    }

    func withStudyExport<Value: Sendable>(
        studyID: UUID,
        id: UUID,
        part: String?,
        readCommitted: Bool = false,
        commit: (@Sendable (AuthorizedExport) async throws -> Void)? = nil,
        read: @escaping @Sendable (AuthorizedExport) async throws -> Value
    ) async throws -> Value {
        try await exportTransaction(
            studyID: studyID, checkLiveBeforeRead: true, readCommitted: readCommitted || commit != nil
        ) { actor, database, sql, _ in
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
        try await openArchiveDownload(studyID: studyID, id: id).body
    }

    func openArchiveDownload(
        studyID: UUID, id: UUID, expectedDescriptor: StudyExportArchiveStorage.Descriptor? = nil
    ) async throws -> (body: HTTPBody, authorizeSegment: @Sendable () async throws -> Void) {
        let actor = try AuthContext.checkIsResearcher()
        // Early authorization reads precede the owner locks. Recheck the committed state after taking those locks.
        return try await withStudyExport(studyID: studyID, id: id, part: "download", readCommitted: true) { job in
            let descriptor = try await job.archiveDescriptor()
            guard expectedDescriptor.map({ $0 == descriptor }) ?? true else { throw ServerError.forbidden }
            return try await self.authorizedArchiveDownload(descriptor, job: job, actor: actor)
        }
    }

    private func authorizedArchiveDownload(
        _ descriptor: StudyExportArchiveStorage.Descriptor, job: AuthorizedExport, actor: AuthContext
    ) async throws -> (body: HTTPBody, authorizeSegment: @Sendable () async throws -> Void) {
        let studyID = job.snapshot.studyID
        let id = job.snapshot.id
        // Full archive authorization already verified the sealed records and still holds their owner locks.
        let checkpoint = ArchiveRetractionCheckpoint(try await Self.tombstoneCount(on: job.sql))
        let authorizeSegment: @Sendable () async throws -> Void = {
            let previous = checkpoint.count.withLock { $0 }
            var waits = 0
            while true {
                do {
                    let checked = try await self.authorizeArchiveSegment(studyID: studyID, id: id, actor: actor, after: previous)
                    checkpoint.count.withLock { $0 = checked }
                    return
                } catch is ConnectionPoolTimeoutError where waits < 5 {
                    // The response has started, so the client cannot repeat only this part. Each wait takes ten seconds.
                    waits += 1
                    try Task.checkCancellation()
                }
            }
        }
        return (try descriptor.download(from: exportStorage, beforeYield: authorizeSegment), authorizeSegment)
    }

    @discardableResult
    func authorizeArchiveSegment(studyID: UUID, id: UUID, actor: AuthContext, after previous: Int64? = nil) async throws -> Int64 {
        // This transaction belongs to body iteration. The HTTP request's disclosure transaction has already committed.
        try await exportDatabases.disclosure.transaction { database in
            guard let sql = database as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
            if sql.dialect.name == "postgresql" {
                // Each statement reads the state that is committed when it starts.
                try await sql.raw("SET TRANSACTION ISOLATION LEVEL READ COMMITTED").run()
            }
            let store = StudyExportCaptureStore(sql: sql)
            let receipt = try await store.receipt(studyID: studyID, id: id)
            let study = try await self.exportStudy(studyID, on: database)
            _ = try await self.liveExportActor(study, actor: actor, on: database)
            // This transaction ends before the part is sent, so locks would not keep a withdrawal or a retraction from
            // committing in between. Without them, a download does not wait for another export of the study.
            // The records are read after the Keycloak request, so that their state is the most recent one.
            try await StudyDataQuery(database: database).checkFrozenOwners(
                receipt.header, scope: ExportScope(receipt.header.scope), locking: false
            )
            guard receipt.hasClinicalEvents else {
                return previous ?? 0
            }
            let count = try await Self.tombstoneCount(on: sql)
            guard count >= (previous ?? 0) else { throw ServerError.unexpectedError }
            if count > (previous ?? 0) {
                try await store.requireNoClinicalRetractions(receipt)
            }
            return count
        }
    }
}
