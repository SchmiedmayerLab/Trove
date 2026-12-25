// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import OpenAPIRuntime
import SQLKit
import TroveAPIServer


extension StudyService {
    private enum ExportExecutionStart: Sendable {
        case ready(Components.Schemas.FrozenExport)
        case render(ExportRender)
        case refused(String)
    }

    private struct ExportRender: Sendable {
        let lease: StudyExportExecution.Lease
        let snapshot: ExportMembership.Header
        let outputCount: Int
        let group: UUID
    }

    private struct PreparedExport: Sendable {
        let file: FrozenExportFile
        let content: StudyExportArchiveStorage.Descriptor
    }

    /// Runs last in the render transaction; tests use it to act or to cancel while it is open.
    @TaskLocal static var renderTransactionEnds: @Sendable () async throws -> Void = {}

    static func exportAuthority(_ study: Study, actor: AuthContext, on database: any Database) async throws {
        guard let group = try await Group.find(study.$group.id, on: database),
              actor.isExactPrincipalInvestigator(groupName: group.name) else { throw ServerError.forbidden }
        try actor.checkExactDataAccess(groupName: group.name)
        guard actor.tokenExpiresAt.map({ $0 > Date() }) ?? true else { throw ServerError.forbidden }
    }

    func liveExportActor(_ study: Study, actor: AuthContext, on database: any Database) async throws -> AuthContext {
        let live = try await authorizationService.grantorAuthority.fetch(actor.auditContext.actor)
        guard live.enabled, live.issuer.utf8.elementsEqual(actor.issuer.utf8), live.subject.utf8.elementsEqual(actor.subject.utf8),
              live.roles.contains(actor.researcherRole) else { throw ServerError.forbidden }
        let current = try AuthContext(
            issuer: live.issuer,
            subject: live.subject,
            email: actor.email,
            roles: live.roles,
            groups: live.groups,
            researcherRole: actor.researcherRole,
            participantRole: actor.participantRole,
            auditConfiguration: AuditConfiguration(applicationRevision: actor.auditContext.applicationRevision),
            executingClientID: actor.executingClientID,
            clientAccess: actor.clientAccess,
            delegationID: actor.delegationID,
            tokenExpiresAt: actor.tokenExpiresAt,
            correlationID: actor.auditContext.correlationID
        )
        try await Self.exportAuthority(study, actor: current, on: database)
        return current
    }

    /// Capture may prefetch objects after checking live authority and before taking the capture locks.
    func exportTransaction<Value: Sendable>(
        studyID: UUID,
        preparing: Bool = false,
        checkLiveBeforeRead: Bool = false,
        relaysCancellation: Bool = false,
        prefetch: (@Sendable (StudyArtifactScope) async throws -> TaskExportObjects)? = nil,
        operation: @escaping @Sendable (AuthContext, any Database, any SQLDatabase, TaskExportObjects) async throws -> Value
    ) async throws -> Value {
        let actor = try AuthContext.checkIsResearcher()
        let study = try await authorizationService.checkResearcherHasStudyDataAccess(studyID, actor: actor, on: repository.database)
        try await Self.exportAuthority(study, actor: actor, on: repository.database)
        guard !repository.database.inTransaction else { throw AuditError.disclosureInsideTransaction }
        let connections = preparing ? exportDatabases.preparation : exportDatabases.disclosure
        let objects: TaskExportObjects
        if let prefetch {
            try Task.checkCancellation()
            _ = try await liveExportActor(study, actor: actor, on: repository.database)
            objects = try await prefetch(.init(studyID: studyID, groupID: study.$group.id))
            try Task.checkCancellation()
        } else {
            objects = TaskExportObjects()
        }
        let run: @Sendable (any Database) async throws -> Value = { database in
            guard let sql = database as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
            // A check after waiting for a lock must see what the previous holder committed.
            if sql.dialect.name == "postgresql" {
                try await sql.raw("SET TRANSACTION ISOLATION LEVEL READ COMMITTED").run()
            }
            if checkLiveBeforeRead {
                _ = try await self.liveExportActor(study, actor: actor, on: database)
            }
            let result = try await operation(actor, database, sql, objects)
            try await Self.exportAuthority(study, actor: actor, on: database)
            return result
        }
        if prefetch != nil || relaysCancellation {
            return try await Self.exportCaptureTransaction(on: connections, run)
        }
        return try await TaskClock.transaction(on: connections, run)
    }

    func createStudyExport(studyID: UUID, input: Components.Schemas.FrozenExportRequest) async throws -> Components.Schemas.FrozenExport {
        let request = try input.requestId.requireId()
        let scope = try ExportScope(input.scope)
        let versions: StudyDataQuery.Versions = input.versions == .history ? .history : .current
        let prefetch = creationPrefetch(studyID: studyID, request: request, scope: scope)
        return try await exportTransaction(
            studyID: studyID, preparing: true, prefetch: prefetch
        ) { actor, database, sql, objects in
            if let id = try await Self.exportID(studyID: studyID, request: request, on: sql) {
                return try await self.replayCapture(studyID: studyID, id: id, input: input, scope: scope, actor: actor, database: database)
            }
            let query = StudyDataQuery(database: database)
            let owners = try await query.lockCaptureOwners(studyID: studyID, scope: scope)
            let study = try await self.repository.lockStudy(id: studyID, on: database)
            try await Self.exportAuthority(study, actor: actor, on: database)
            try await query.verifyCaptureOwners(owners, studyID: studyID, scope: scope)
            try Task.checkCancellation()
            let snapshot = ExportMembership.Header(
                studyID: studyID,
                id: UUID(),
                projectionSeed: UUID(),
                capturedAt: try TaskOccurrenceStore.microseconds(TaskClock.now()),
                versions: input.versions,
                scope: scope.value,
                subjectOwners: try await scope.sealSubjectOwners(studyID: studyID, on: sql)
            )
            var writer = try await StudyExportCaptureStore(sql: sql).begin(snapshot)
            try await self.captureClinical(versions: versions, scope: scope, owners: owners, query: query, writer: &writer)
            try await self.captureOmissionEvidence(scope: scope, owners: owners, sql: sql, writer: &writer)
            if scope.value.tasksAndQuestionnaires {
                try await self.captureTasks(study: study, scope: scope, owners: owners, objects: objects, query: query, writer: &writer)
            }
            try Task.checkCancellation()
            try await writer.seal(request: request)
            try await StudyExportExecution(sql: sql).enqueue(snapshot.id)
            let live = try await self.liveExportActor(study, actor: actor, on: database)
            try await Self.exportAudit(.exportCreated, snapshot: snapshot, actor: live, study: study, part: nil, on: database)
            try await Self.exportAudit(.exportDisclosure, snapshot: snapshot, actor: live, study: study, part: "manifest", on: database)
            return snapshot.manifest(outputCount: writer.outputCount)
        }
    }

    // swiftlint:disable:next function_parameter_count
    private func replayCapture(
        studyID: UUID,
        id: UUID,
        input: Components.Schemas.FrozenExportRequest,
        scope: ExportScope,
        actor: AuthContext,
        database: any Database
    ) async throws -> Components.Schemas.FrozenExport {
        guard let sql = database as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
        let job = try await self.loadExport(studyID: studyID, id: id, actor: actor, on: database, sql: sql)
        guard job.snapshot.versions == input.versions,
              try ExportScope.sameSelection(job.snapshot.scope, scope.value) else {
            throw ServerError.conflict("Export request ID already used")
        }
        let manifest = try await job.manifest()
        let live = try await self.liveExportActor(job.study, actor: actor, on: database)
        try await Self.exportAudit(
            .exportDisclosure, snapshot: job.snapshot, actor: live, study: job.study, part: "manifest", on: database
        )
        return manifest
    }

    func loadExport(
        studyID: UUID, id: UUID, actor: AuthContext, on database: any Database, sql: any SQLDatabase
    ) async throws -> AuthorizedExport {
        let receipt = try await StudyExportCaptureStore(sql: sql).receipt(studyID: studyID, id: id)
        return try await authorizeExport(receipt, actor: actor, on: database, sql: sql, sealed: true)
    }

    /// Without owner locks, the result only allows staging private bytes. Publication and the start of every disclosure need the locks.
    /// Rendering checks every member before the export has any content. Of a `sealed` export, the captured clinical records are
    /// checked again only after a change that could refuse one of them.
    nonisolated(nonsending) func authorizeExport(
        _ receipt: StudyExportCaptureStore.Receipt,
        actor: AuthContext,
        on database: any Database,
        sql: any SQLDatabase,
        locksOwners: Bool = true,
        sealed: Bool = false,
        consumer: ClinicalGrantConsumer = { _, _, _, _ in }
    ) async throws -> AuthorizedExport {
        let header = receipt.header
        let scope = try ExportScope(header.scope)
        let studyID = header.studyID
        let query = StudyDataQuery(database: database)
        let store = StudyExportCaptureStore(sql: sql)
        try await query.checkFrozenOwners(header, scope: scope, locking: locksOwners)
        let study = if locksOwners {
            try await repository.lockStudy(id: studyID, on: database)
        } else {
            try await exportStudy(studyID, on: database)
        }
        try await Self.exportAuthority(study, actor: actor, on: database)
        if !sealed { try await store.verifyOmissionEvidence(receipt, scope: scope) }
        let pauses = if scope.value.tasksAndQuestionnaires {
            try await TaskExportMember.PauseHistory.load(study: studyID, capturedAt: header.capturedAt, on: database)
        } else {
            TaskExportMember.PauseHistory(intervals: [], capturedAt: header.capturedAt)
        }
        var outputCount = 0
        if sealed { try await store.requireNoClinicalRetractions(receipt) }
        let checksRecords = sealed ? try await store.requiresClinicalCheck(receipt, on: database) : receipt.hasClinicalEvents
        try await StudyExportCaptureStore.Replay.with { replay in
            try await store.forEachTaskPage(receipt, replay: replay) { tasks in
                try await TaskExportMember.check(tasks, study: study, scope: scope, pauses: pauses, on: database)
                if checksRecords { try await replay.rememberTaskResponses(tasks) }
                outputCount += tasks.reduce(0) { $0 + ($1.completion == nil ? 1 : 2) }
            }
            guard checksRecords else {
                outputCount = receipt.outputCount
                return
            }
            let pass = ClinicalPass(header: header, scope: scope, query: query)
            try await store.forEachClinicalBatch(receipt, replay: replay) { batch in
                try await self.authorizeClinicalBatch(batch, in: pass, replay: replay, consumer: consumer)
                outputCount += batch.reduce(0) { $0 + $1.event.outputs.count }
            }
        }
        guard outputCount == receipt.outputCount else { throw ServerError.unexpectedError }
        return AuthorizedExport(snapshot: header, outputCount: outputCount, study: study, sql: sql, pageBytes: exportLimits.pageBytes)
    }

    func queueStudyExport(studyID: UUID, id: UUID) async throws -> Components.Schemas.FrozenExport {
        try await exportTransaction(studyID: studyID, checkLiveBeforeRead: true) { actor, database, sql, _ in
            let job = try await self.loadExport(studyID: studyID, id: id, actor: actor, on: database, sql: sql)
            let live = try await self.liveExportActor(job.study, actor: actor, on: database)
            if try await job.manifest().status == .queued, try await StudyExportDispatch(sql: sql).enqueue(id, by: live) {
                try await Self.exportAudit(
                    .exportPreparationRequested, snapshot: job.snapshot, actor: live, study: job.study, part: nil, on: database
                )
            }
            let manifest = try await job.manifest()
            try await Self.exportAudit(
                .exportDisclosure, snapshot: job.snapshot, actor: live, study: job.study, part: "manifest", on: database
            )
            return manifest
        }
    }

    func executeStudyExport(
        studyID: UUID,
        id: UUID,
        dispatch: StudyExportDispatch.Candidate? = nil,
        archiveSegmentSize: Int = StudyExportArchiveStorage.segmentSize,
        waitForHeartbeat: @escaping @Sendable () async throws -> Void = {
            try await Task.sleep(for: .seconds(StudyExportExecution.leaseSeconds / 5))
        }
    ) async throws -> Components.Schemas.FrozenExport {
        let discloseManifest = dispatch == nil
        let start = try await startExportExecution(studyID: studyID, id: id, dispatch: dispatch)
        let render: ExportRender
        switch start {
        case .ready(let manifest): return manifest
        case .render(let claimed): render = claimed
        case .refused(let reason): throw ServerError.conflict(reason)
        }
        do {
            // The heartbeat runs until publication has committed or failed. It returns nothing, so the manifest ends the group.
            return try await withThrowingTaskGroup(of: Components.Schemas.FrozenExport?.self) { workers in
                workers.addTask {
                    let ready = try await self.renderExport(render, segmentSize: archiveSegmentSize)
                    return try await self.publishExport(ready, studyID: studyID, lease: render.lease, discloseManifest: discloseManifest)
                }
                workers.addTask {
                    try await self.maintainExportLease(render.lease, wait: waitForHeartbeat)
                    return nil
                }
                defer { workers.cancelAll() }
                while let result = try await workers.next() {
                    if let result {
                        return result
                    }
                }
                throw ServerError.unexpectedError
            }
        } catch {
            // Both workers have stopped. The locator survives cancellation, ambiguous commits and late PUTs.
            // If neither statement succeeds, the lease expires and the next claim counts the attempt.
            if Task.isCancelled {
                _ = try? await exportLeaseHeartbeat.release(render.lease)
            } else {
                // Only the worker acts for the requester, so only its refusal blocks the request.
                let denied = dispatch != nil && StudyExportDispatch.isDenial(error)
                try? await StudyExportDispatch.recordFailure(of: render.lease, denied: denied, on: repository.database)
            }
            // The worker can observe a committed file on its next iteration without disclosing it.
            guard discloseManifest, let recovered = try await recoverStudyExport(studyID: studyID, lease: render.lease) else { throw error }
            return recovered
        }
    }

    private func startExportExecution(
        studyID: UUID, id: UUID, dispatch: StudyExportDispatch.Candidate?
    ) async throws -> ExportExecutionStart {
        // A researcher who lost access learns nothing about the export and starts no work. The worker has resolved its requester.
        try await exportTransaction(
            studyID: studyID, preparing: true, checkLiveBeforeRead: dispatch == nil
        ) { actor, database, sql, _ in
            let receipt = try await StudyExportCaptureStore(sql: sql).receipt(studyID: studyID, id: id)
            let ready = try await sql.raw("SELECT 1 FROM study_export_files WHERE id = \(bind: id)").first()
            if ready != nil {
                let job = try await self.authorizeExport(receipt, actor: actor, on: database, sql: sql, sealed: true)
                let manifest = try await job.manifest()
                if dispatch == nil {
                    let live = try await self.liveExportActor(job.study, actor: actor, on: database)
                    try await Self.exportAudit(
                        .exportDisclosure, snapshot: job.snapshot, actor: live, study: job.study, part: "manifest", on: database
                    )
                }
                return .ready(manifest)
            }
            guard dispatch.map({ $0.jobID == id && $0.studyID == studyID }) ?? true else { throw ServerError.unexpectedError }
            let lease: StudyExportExecution.Lease
            switch try await StudyExportDispatch(sql: sql).claim(id, for: dispatch) {
            case .started(let started): lease = started
            // The caller throws after the commit, which keeps the count of an attempt that had expired.
            case .refused(let reason): return .refused(reason)
            }
            // A claim discloses nothing. Rendering checks the captured records, and publication looks for changes under locks.
            let study = try await self.exportStudy(studyID, on: database)
            return .render(ExportRender(
                lease: lease, snapshot: receipt.header, outputCount: receipt.outputCount, group: study.$group.id
            ))
        }
    }

    /// A failed commit acknowledgment can leave this attempt's immutable file published.
    /// Recheck authority and audit the disclosure in a new transaction before returning it.
    func recoverStudyExport(studyID: UUID, lease: StudyExportExecution.Lease) async throws -> Components.Schemas.FrozenExport? {
        try Task.checkCancellation()
        return try await exportTransaction(studyID: studyID) { actor, database, sql, _ in
            guard try await StudyExportExecution(sql: sql).isPublished(lease) else {
                return nil
            }
            let job = try await self.loadExport(studyID: studyID, id: lease.jobID, actor: actor, on: database, sql: sql)
            let manifest = try await job.manifest()
            guard manifest.status == .ready else { throw ServerError.unexpectedError }
            let live = try await self.liveExportActor(job.study, actor: actor, on: database)
            try await Self.exportAudit(
                .exportDisclosure, snapshot: job.snapshot, actor: live, study: job.study, part: "manifest", on: database
            )
            return manifest
        }
    }

    private func renderExport(_ render: ExportRender, segmentSize: Int) async throws -> PreparedExport {
        let sink = try StudyExportArchiveSink(
            storage: exportStorage, jobID: render.lease.jobID, attemptID: render.lease.attemptID, segmentSize: segmentSize
        )
        // Rendering only prepares private bytes. Publication obtains its own authorization fence.
        var file = try await buildFile(render)
        try await file.writeArchive(to: sink)
        return try await PreparedExport(file: file, content: sink.finish())
    }

    private func publishExport(
        _ ready: PreparedExport, studyID: UUID, lease: StudyExportExecution.Lease, discloseManifest: Bool
    ) async throws -> Components.Schemas.FrozenExport {
        try Task.checkCancellation()
        // A lost lease must also stop publication. The heartbeat commits its renewals meanwhile.
        return try await exportTransaction(
            studyID: studyID, preparing: true, relaysCancellation: true
        ) { actor, database, sql, _ in
            // The index grows with the export, so it is written before the locks. A refusal rolls it back.
            try await ready.file.insertIndex(under: lease, on: sql)
            try Task.checkCancellation()
            let job = try await self.loadExport(studyID: studyID, id: lease.jobID, actor: actor, on: database, sql: sql)
            let live = try await self.liveExportActor(job.study, actor: actor, on: database)
            try Task.checkCancellation()
            try await Self.exportAudit(.exportExecuted, snapshot: job.snapshot, actor: live, study: job.study, part: nil, on: database)
            if discloseManifest {
                try await Self.exportAudit(
                    .exportDisclosure, snapshot: job.snapshot, actor: live, study: job.study, part: "manifest", on: database
                )
            }
            // Only here publication locks the execution. Everything that can wait or take long comes before.
            try await ready.file.insert(content: ready.content, on: database)
            return try await job.manifest()
        }
    }

    private func buildFile(_ render: ExportRender) async throws -> FrozenExportFile {
        let studyID = render.snapshot.studyID
        // The transaction body runs in another task and does not see the caller's task-local values.
        let ends = Self.renderTransactionEnds
        // Fluent runs the transaction body in its own task. A lost lease must still stop rendering.
        var file = try await exportTransaction(studyID: studyID, preparing: true, relaysCancellation: true) { actor, database, sql, _ in
            let snapshot = render.snapshot
            let receipt = try await StudyExportCaptureStore(sql: sql).receipt(studyID: studyID, id: snapshot.id)
            var clinical = try FrozenExportFile(snapshot: snapshot, outputCount: render.outputCount)
            let authorized = try await self.renderClinical(receipt, actor: actor, on: database, sql: sql, into: &clinical)
            guard authorized.outputCount == render.outputCount else { throw ServerError.unexpectedError }
            try await clinical.renderOmissions(jobID: snapshot.id, on: sql)
            try await ends()
            return clinical
        }
        try await renderTaskPages(into: &file, render: render)
        return file
    }

    /// Projects each captured event from its verified grant pages into private bytes, without holding locks on the owners.
    nonisolated(nonsending) func renderClinical(
        _ receipt: StudyExportCaptureStore.Receipt,
        actor: AuthContext,
        on database: any Database,
        sql: any SQLDatabase,
        into file: inout FrozenExportFile
    ) async throws -> AuthorizedExport {
        let header = receipt.header
        let versions: StudyDataQuery.Versions = header.versions == .history ? .history : .current
        var pending: StudyExportClinicalRecord?
        let authorized = try await authorizeExport(
            receipt, actor: actor, on: database, sql: sql, locksOwners: false
        ) { event, retained, grants, last in
            var record = try pending ?? StudyExportClinicalRecord(event, header: header)
            pending = nil
            guard record.eventID == event.outputs.first?.eventID else { throw ServerError.unexpectedError }
            try record.append(grants)
            guard last else {
                pending = record
                return
            }
            let projected = try record.project(retained, versions: versions)
            try file.append(clinical: projected, outputs: event.outputs, header: header, revisions: record.revisions(node:))
        }
        guard pending == nil else { throw ServerError.unexpectedError }
        return authorized
    }

    nonisolated(nonsending) private func renderTaskPages(into file: inout FrozenExportFile, render: ExportRender) async throws {
        let database = exportDatabases.preparation
        guard let sql = database as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
        let artifacts = ArtifactStore(database: database, storage: exportStorage)
        let store = StudyExportCaptureStore(sql: sql)
        let studyID = render.snapshot.studyID
        let receipt = try await store.receipt(studyID: studyID, id: render.snapshot.id)
        var nextRevision = try await store.nextTaskRevision(receipt, after: 0)
        guard nextRevision != nil else {
            guard receipt.taskCount == 0 else { throw ServerError.unexpectedError }
            return
        }
        try await StudyExportCaptureStore.Replay.with { replay in
            var rendered: Int64 = 0
            while let revision = nextRevision {
                try Task.checkCancellation()
                let instruments = try await store.taskInstruments(receipt, revision: revision)
                guard let id = instruments.first?.publicationID else { throw ServerError.unexpectedError }
                let publication = try await TaskExportPublication.load(instruments, group: render.group, using: artifacts)
                let definitions = try StudyTaskProjection.definitions(publication, publicationID: id)
                try file.append(
                    definitions: definitions,
                    publication: id,
                    revision: revision,
                    originalQuestionnaires: publication.questionnaires.mapValues(\.bytes)
                )
                try await store.forEachTaskPage(receipt, replay: replay, revision: revision) { tasks in
                    for task in tasks {
                        try Task.checkCancellation()
                        let projection = try await self.taskDelivery(task, publication: publication, render: render, using: artifacts)
                        try file.append(task: task, projection: projection)
                        rendered += 1
                    }
                }
                nextRevision = try await store.nextTaskRevision(receipt, after: revision)
            }
            guard rendered == receipt.taskCount else { throw ServerError.unexpectedError }
            if rendered > 0 {
                try await file.renderTaskEnrollments(from: replay, header: receipt.header)
            }
        }
    }

    private func taskDelivery(
        _ task: TaskExportMember, publication: TaskExportPublication, render: ExportRender, using artifacts: ArtifactStore
    ) async throws -> StudyExportProjection {
        guard let questionnaire = publication.questionnaires[task.instrument.componentID] else { throw ServerError.unexpectedError }
        let pins = try StudyTaskDefinitions.resolve(
            publication.graph,
            study: task.instrument.studyID,
            revision: task.instrument.revision,
            component: task.instrument.componentID,
            questionnaire: questionnaire.canonical
        )
        let response = try await task.acceptedResponse(group: render.group, using: artifacts)
        return try StudyTaskProjection.deliveryProjection(
            task, pins: pins, questionnaire: questionnaire.canonical, response: response
        )
    }
}
