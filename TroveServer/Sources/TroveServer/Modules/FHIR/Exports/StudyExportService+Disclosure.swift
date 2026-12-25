// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import AsyncKit
import Fluent
import Foundation
import OpenAPIRuntime
import SQLKit
import TroveAPIServer


extension StudyService {
    /// The pause before a part of a browser download asks an unavailable identity provider again.
    @TaskLocal static var waitForIdentityProvider: @Sendable () async throws -> Void = {
        try await Task.sleep(for: .seconds(10))
    }

    private static func checkOwners(_ receipt: StudyExportCaptureStore.Receipt, on database: any Database) async throws {
        let header = receipt.header
        try await StudyDataQuery(database: database).checkFrozenOwners(header, scope: ExportScope(header.scope), locking: false)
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

    /// Confirms the researcher's current access to the exports of a study without reading one.
    func checkExportAccess(studyID: UUID) async throws {
        let actor = try AuthContext.checkIsResearcher()
        let study = try await authorizationService.checkResearcherHasStudyDataAccess(studyID, actor: actor, on: repository.database)
        try await Self.exportAuthority(study, actor: actor, on: repository.database)
        _ = try await liveExportActor(study, actor: actor, on: repository.database)
    }

    func exportStudy(_ id: UUID, on database: any Database) async throws -> Study {
        guard let study = try await Study.find(id, on: database) else {
            throw ServerError.notFound(resource: "Study", identifier: id.uuidString)
        }
        return study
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
                // A dispatched capture already sealed its count. Polling discloses only its status and capture metadata,
                // so it takes no locks and stays possible while another export has them. Publication looks for changes under locks.
                study = try await self.exportStudy(studyID, on: database)
                try await Self.checkOwners(receipt, on: database)
                try await store.requireNoClinicalRetractions(receipt)
                var pending = receipt.header.manifest(outputCount: receipt.outputCount)
                pending.preparation = preparation
                manifest = pending
            } else {
                let job = try await self.authorizeExport(receipt, actor: actor, on: database, sql: sql, sealed: true)
                study = job.study
                manifest = try await job.manifest()
            }
            let live = try await self.liveExportActor(study, actor: actor, on: database)
            try await Self.exportAudit(.exportDisclosure, snapshot: receipt.header, actor: live, study: study, part: "manifest", on: database)
            return manifest
        }
    }

    func withStudyExport<Value: Sendable>(
        studyID: UUID,
        id: UUID,
        part: String?,
        commit: (@Sendable (AuthorizedExport) async throws -> Void)? = nil,
        read: @escaping @Sendable (AuthorizedExport) async throws -> Value
    ) async throws -> Value {
        try await exportTransaction(studyID: studyID, checkLiveBeforeRead: true) { actor, database, sql, _ in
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

    /// `verifySession` confirms the live session for each part of a download whose actor no longer depends on its token.
    /// A token without a session authorizes parts until it expires.
    func openArchiveDownload(
        studyID: UUID,
        id: UUID,
        expectedDescriptor: StudyExportArchiveStorage.Descriptor? = nil,
        verifySession: (@Sendable () async throws -> Void)? = nil
    ) async throws -> (body: HTTPBody, authorizeSegment: @Sendable () async throws -> Void) {
        let actor = try AuthContext.checkIsResearcher()
        // Early authorization reads precede the owner locks. Recheck the committed state after taking those locks.
        return try await withStudyExport(studyID: studyID, id: id, part: "download") { job in
            let descriptor = try await job.archiveDescriptor()
            guard expectedDescriptor.map({ $0 == descriptor }) ?? true else { throw ServerError.forbidden }
            return try self.authorizedArchiveDownload(descriptor, job: job, actor: actor, verifySession: verifySession)
        }
    }

    private func authorizedArchiveDownload(
        _ descriptor: StudyExportArchiveStorage.Descriptor,
        job: AuthorizedExport,
        actor: AuthContext,
        verifySession: (@Sendable () async throws -> Void)?
    ) throws -> (body: HTTPBody, authorizeSegment: @Sendable () async throws -> Void) {
        let studyID = job.snapshot.studyID
        let id = job.snapshot.id
        let authorizeSegment: @Sendable () async throws -> Void = {
            var waits = 0
            while true {
                do {
                    try await self.authorizeArchiveSegment(studyID: studyID, id: id, actor: actor, verifySession: verifySession)
                    return
                } catch is ConnectionPoolTimeoutError where waits < 5 {
                    // The response has started, so the client cannot repeat only this part. Each wait takes ten seconds.
                    waits += 1
                    try Task.checkCancellation()
                } catch where verifySession != nil && waits < 5 && ServerError.isTemporary(error) {
                    // An identity provider that does not answer has not confirmed the session. A long download can wait for it.
                    waits += 1
                    try await Self.waitForIdentityProvider()
                }
            }
        }
        return (try descriptor.download(from: exportStorage, beforeYield: authorizeSegment), authorizeSegment)
    }

    func authorizeArchiveSegment(
        studyID: UUID, id: UUID, actor: AuthContext, verifySession: (@Sendable () async throws -> Void)? = nil
    ) async throws {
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
            // The transaction ends before the part is sent, so locks could not keep a change from committing in between.
            // Without them, a download does not wait for another export and asks Keycloak while it holds no lock. A participant
            // or record that changes after its check stops the next part. The researcher's access and session come last.
            try await Self.checkOwners(receipt, on: database)
            try await store.requireNoClinicalRetractions(receipt)
            _ = try await self.liveExportActor(study, actor: actor, on: database)
            try await verifySession?()
        }
    }
}
