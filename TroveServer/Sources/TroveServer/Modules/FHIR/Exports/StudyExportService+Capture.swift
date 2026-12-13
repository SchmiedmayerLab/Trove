// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit
import Synchronization


extension StudyService {
    static func exportID(studyID: UUID, request: UUID, on sql: any SQLDatabase) async throws -> UUID? {
        try await sql.raw("""
            SELECT id FROM study_export_jobs WHERE study_id = \(bind: studyID) AND request_id = \(bind: request)
            """)
            .first()?
            .decode(column: "id", as: UUID.self)
    }

    /// Fluent starts the transaction body in a separate task. Relay cancellation until it leaves the transaction.
    static func exportCaptureTransaction<Value: Sendable>(
        on database: any Database, _ operation: @escaping @Sendable (any Database) async throws -> Value
    ) async throws -> Value {
        let state = Mutex((cancelled: false, task: Optional<Task<Value, any Error>>.none))
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await TaskClock.transaction(on: database) { transaction in
                let task = try state.withLock { state in
                    guard !state.cancelled else { throw CancellationError() }
                    let task = Task {
                        try Task.checkCancellation()
                        let result = try await operation(transaction)
                        try Task.checkCancellation()
                        return result
                    }
                    state.task = task
                    return task
                }
                return try await task.value
            }
        } onCancel: {
            let task = state.withLock { state in
                state.cancelled = true
                return state.task
            }
            task?.cancel()
        }
    }

    /// Creation reads only the publication archives; an existing request reads none.
    func creationPrefetch(
        studyID: UUID, request: UUID, scope: ExportScope
    ) -> @Sendable (StudyArtifactScope) async throws -> TaskExportObjects {
        let artifacts = ArtifactStore(database: repository.database, storage: exportStorage)
        let database = repository.database
        return { custody in
            let openedBy = TaskClock.now()
            let plan: TaskExportObjects.PrefetchPlan? = try await Self.exportCaptureTransaction(on: database) { transaction in
                guard let sql = transaction as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
                if sql.dialect.name == "postgresql" {
                    try await sql.raw("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ READ ONLY").run()
                }
                let existing = try await Self.exportID(studyID: studyID, request: request, on: sql)
                try Task.checkCancellation()
                guard existing == nil else {
                    return nil
                }
                try await scope.validateCaptureSubjects(studyID: studyID, on: sql)
                guard scope.value.tasksAndQuestionnaires else {
                    return nil
                }
                let pauses = try await TaskExportMember.PauseHistory.load(study: studyID, capturedAt: openedBy, on: transaction)
                return try await TaskExportObjects.plan { after in
                    try await TaskExportMember.publicationPrefetchPage(
                        study: studyID, scope: scope, after: after, pauses: pauses, on: transaction
                    )
                }
            }
            try Task.checkCancellation()
            guard let plan else {
                return TaskExportObjects()
            }
            return try await TaskExportObjects.fetch(plan, custody: custody, using: artifacts)
        }
    }

    func captureOmissionEvidence(
        scope: ExportScope, owners: StudyDataQuery.CaptureOwners, sql: any SQLDatabase, writer: inout StudyExportCaptureStore.Writer
    ) async throws {
        var after: StudyExportOmissionEvidence?
        while true {
            try Task.checkCancellation()
            let page = try await StudyExportOmissionCounts.page(
                writer.header, scope: scope, through: writer.omissionWatermark, after: after, on: sql
            )
            guard let cursor = page.last else {
                return
            }
            _ = try await owners.snapshots(for: page.map { ($0.enrollmentID, $0.participantID) })
            try await writer.appendOmissionEvidence(page)
            after = cursor
        }
    }

    func captureClinical(
        versions: StudyDataQuery.Versions,
        scope: ExportScope,
        owners: StudyDataQuery.CaptureOwners,
        query: StudyDataQuery,
        writer: inout StudyExportCaptureStore.Writer
    ) async throws {
        let studyID = writer.header.studyID
        guard let sql = query.database as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
        let selection = try scope.outputPredicate(on: sql)
        let authorities = StudyDataQuery.RowSelectionAuthorities()
        var candidates = try await StudyDataQuery.CaptureEvents(studyID: studyID, versions: versions, scope: scope, on: sql)
        while true {
            try Task.checkCancellation()
            let candidateEvents = try await candidates.next()
            guard !candidateEvents.isEmpty else { break }
            let outputs = try await query.captureOutputs(events: candidateEvents, studyID: studyID, versions: versions, scope: scope)
            guard !outputs.isEmpty else { continue }
            let ends = try await owners.snapshots(for: outputs.map { ($0.enrollmentID, $0.participantID) })
            let events = Dictionary(grouping: outputs, by: \.eventID)
            let receiving = try await StudyDeviceUnitDisclosure.receivingEvents(Set(events.keys), studyID: studyID, on: query.database)
            // Grant pages join only this page's outputs, never the study's complete eligible set.
            let eligible = StudyDataQuery.eligibleOutputs(
                studyID: studyID, versions: versions, on: sql, matching: "(\(selection)) AND n.id IN (\(binds: outputs.map(\.nodeID)))"
            )
            let firstPages = try await query.captureFirstGrantPages(outputs, studyID: studyID, eligible: eligible)
            var seen = Set<UUID>()
            for first in outputs where seen.insert(first.eventID).inserted {
                guard let eventOutputs = events[first.eventID], let enrollment = ends[first.enrollmentID] else { throw ServerError.unexpectedError }
                let ids = eventOutputs.map(\.nodeID)
                let event = try await StudyDataExportStore(database: query.database).retainedEvent(id: first.eventID, forStudyDisclosure: true)
                try await writer.appendEvent(eventOutputs, enrollment: enrollment, receiving: receiving.contains(first.eventID)) { after in
                    let grants = if let after {
                        try await query.captureGrantPage(nodeIDs: ids, studyID: studyID, eligible: eligible, after: after)
                    } else {
                        firstPages[first.eventID] ?? []
                    }
                    if !grants.isEmpty {
                        try await self.checkExportRows(
                            eventOutputs, event: event, grants: grants, scope: scope, studyID: studyID, query: query, authorities: authorities
                        )
                    }
                    return grants
                }
            }
        }
        try await candidates.close()
    }

    // swiftlint:disable:next function_parameter_count
    func captureTasks(
        study: Study,
        scope: ExportScope,
        owners: StudyDataQuery.CaptureOwners,
        objects: TaskExportObjects,
        query: StudyDataQuery,
        writer: inout StudyExportCaptureStore.Writer
    ) async throws {
        let database = query.database
        let pauses = try await TaskExportMember.PauseHistory.load(
            study: writer.header.studyID, capturedAt: writer.header.capturedAt, on: database
        )
        var after: String?
        repeat {
            try Task.checkCancellation()
            let page = try await TaskExportMember.exportPage(
                study: writer.header.studyID, scope: scope, after: after, pauses: pauses, on: database
            )
            let enrollments = try await owners.snapshots(for: page.members.map { ($0.enrollment, $0.participant) })
            var cache = TaskExportMember.AuthorizationCache()
            for task in page.members { try await task.authorize(group: study.$group.id, cache: &cache, on: database) }
            // Locked membership determines which archives enter the export. A withdrawal can leave
            // unused archives in the spool. Each archive still required here must have been prefetched.
            try await checkTaskPublications(page.members, group: study.$group.id, objects: objects, on: database)
            try await writer.append(page.members, enrollments: enrollments)
            after = page.next
        } while after != nil
    }

    // swiftlint:disable:next function_parameter_count
    func checkExportRows(
        _ outputs: [StudyDataQuery.Output],
        event: ValidatedExchangeEvent,
        grants: [StudyDataFence.Grant],
        scope: ExportScope,
        studyID: UUID,
        query: StudyDataQuery,
        authorities: StudyDataQuery.RowSelectionAuthorities
    ) async throws {
        try event.frozenTaskLineage?.requireScope(outputs: outputs, grants: grants, study: studyID)
        let facts = Dictionary(uniqueKeysWithValues: event.outputs.map { ($0.fullURL, $0) })
        let extents = Dictionary(uniqueKeysWithValues: event.collectionOutputs.compactMap { output in
            output.rowExtent.map { (output.fullURL, $0) }
        })
        let byNode = Dictionary(grouping: grants, by: \.nodeID)
        for output in outputs {
            guard let retained = facts[output.fullURL],
                  try scope.includesRecording(retained, rowExtent: extents[output.fullURL]) else { throw ServerError.forbidden }
            for grant in byNode[output.nodeID] ?? [] {
                try await query.requireEveryRowSelected(
                    event, output: output, grant: grant, studyID: studyID, otherwise: .forbidden, authorities: authorities
                )
            }
        }
    }

    private func checkTaskPublications(
        _ tasks: [TaskExportMember], group: UUID, objects: TaskExportObjects, on database: any Database
    ) async throws {
        let artifacts = ArtifactStore(database: database, storage: exportStorage)
        for instruments in Dictionary(grouping: tasks.map(\.instrument), by: \.publicationID).values {
            _ = try await TaskExportPublication.load(instruments, group: group, using: artifacts, prefetched: objects)
        }
    }
}
