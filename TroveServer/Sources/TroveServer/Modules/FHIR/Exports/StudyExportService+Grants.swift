// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation


extension StudyService {
    /// Receives exact live matches of one captured event in grant UUID order, with its retained source event.
    /// `last` marks the event's final batch. An error can still follow it, from a later event or the closing
    /// membership checks, so a consumer may stage private bytes only. The caller holds the owner and study locks
    /// and must finish the whole authorization transaction before disclosure.
    typealias ClinicalGrantConsumer = (StudyExportCaptureStore.Event, ValidatedExchangeEvent, [StudyDataFence.Grant], Bool) async throws -> Void

    /// One authorization pass over a sealed capture. Row-selection facts are shared by all its events.
    struct ClinicalPass {
        let header: ExportMembership.Header
        let scope: ExportScope
        let query: StudyDataQuery
        let authorities = StudyDataQuery.RowSelectionAuthorities()
    }

    /// The live state that one sealed batch is verified against.
    private struct ClinicalBatch {
        let pass: ClinicalPass
        let receiving: Set<UUID>

        var header: ExportMembership.Header { pass.header }
        var scope: ExportScope { pass.scope }
        var query: StudyDataQuery { pass.query }
    }

    /// Reads the device-unit policy once for a sealed group of events. Consecutive events with only
    /// inline grants share their output and grant reads. An event with sealed pages verifies each page.
    nonisolated(nonsending) func authorizeClinicalBatch(
        _ batch: [StudyExportCaptureStore.GrantPages],
        in pass: ClinicalPass,
        replay: StudyExportCaptureStore.Replay,
        consumer: ClinicalGrantConsumer
    ) async throws {
        let events = try batch.map { pages in
            guard let first = pages.event.outputs.first else { throw ServerError.unexpectedError }
            return first.eventID
        }
        let receiving = try await StudyDeviceUnitDisclosure.receivingEvents(
            Set(events), studyID: pass.header.studyID, on: pass.query.database
        )
        let live = ClinicalBatch(pass: pass, receiving: receiving)
        func offer(
            _ event: StudyExportCaptureStore.Event, _ retained: ValidatedExchangeEvent, _ grants: [StudyDataFence.Grant], _ last: Bool
        ) async throws {
            var retained = retained
            if last, let origin = retained.frozenTaskLineage, pass.scope.value.tasksAndQuestionnaires {
                retained.frozenTaskLineage = try await replay.authorizeTaskResponse(origin)
            }
            try await consumer(event, retained, grants, last)
        }
        var start = 0
        while start < batch.count {
            var end = start + 1
            if batch[start].isInline {
                while end < batch.count, batch[end].isInline { end += 1 }
                try await authorizeInlineEvents(batch[start..<end].map(\.event), live: live, consumer: offer)
            } else {
                try await authorizePagedEvent(batch[start], live: live, consumer: offer)
            }
            start = end
        }
    }

    nonisolated(nonsending) private func authorizeInlineEvents(
        _ events: [StudyExportCaptureStore.Event], live: ClinicalBatch, consumer: ClinicalGrantConsumer
    ) async throws {
        let header = live.header, scope = live.scope, query = live.query
        var byID: [UUID: StudyExportCaptureStore.Event] = [:]
        var ends: [UUID: Date] = [:]
        var captured: Set<UUID> = []
        for event in events {
            guard let first = event.outputs.first, byID.updateValue(event, forKey: first.eventID) == nil else {
                throw ServerError.unexpectedError
            }
            ends[first.enrollmentID] = event.enrollmentEnd
            if event.receivesDeviceUnits { captured.insert(first.eventID) }
        }
        let membership = ExportMembership(
            header: header,
            outputs: events.flatMap(\.outputs),
            grants: Set(events.flatMap(\.grants)),
            enrollmentEnds: ends,
            receiving: captured
        )
        let store = StudyDataExportStore(database: query.database)
        try await query.forEachFrozenPage(membership, scope: scope, verifiedReceiving: live.receiving) { fence in
            let grants = Dictionary(grouping: fence.grants, by: \.nodeID)
            var visited: Set<UUID> = []
            // Each frozen page holds complete events in capture order.
            for output in fence.page.outputs where visited.insert(output.eventID).inserted {
                guard let event = byID[output.eventID] else { throw ServerError.unexpectedError }
                let retained = try await store.retainedEvent(id: output.eventID, forStudyDisclosure: true)
                let verified = event.outputs.flatMap { grants[$0.nodeID] ?? [] }.sorted { $0.id < $1.id }
                try await self.checkExportRows(
                    event.outputs,
                    event: retained,
                    grants: verified,
                    scope: scope,
                    studyID: header.studyID,
                    query: query,
                    authorities: live.pass.authorities
                )
                try await consumer(event, retained, verified, true)
            }
        }
    }

    nonisolated(nonsending) private func authorizePagedEvent(
        _ pages: StudyExportCaptureStore.GrantPages, live: ClinicalBatch, consumer: ClinicalGrantConsumer
    ) async throws {
        let header = live.header, scope = live.scope, query = live.query
        let event = pages.event
        guard let first = event.outputs.first else { throw ServerError.unexpectedError }
        let captured: Set<UUID> = event.receivesDeviceUnits ? [first.eventID] : []
        let ends = event.enrollmentEnd.map { [first.enrollmentID: $0] } ?? [:]
        let retained = try await StudyDataExportStore(database: query.database).retainedEvent(id: first.eventID, forStudyDisclosure: true)
        try await pages.read { grants, last in
            let nodeIDs = Set(grants.map(\.nodeID))
            let membership = ExportMembership(
                header: header,
                outputs: event.outputs.filter { nodeIDs.contains($0.nodeID) },
                grants: Set(grants),
                enrollmentEnds: ends,
                receiving: captured
            )
            try await query.forEachFrozenPage(membership, scope: scope, verifiedReceiving: live.receiving) { fence in
                try await self.checkExportRows(
                    fence.page.outputs,
                    event: retained,
                    grants: fence.grants,
                    scope: scope,
                    studyID: header.studyID,
                    query: query,
                    authorities: live.pass.authorities
                )
                try await consumer(event, retained, fence.grants.sorted { $0.id < $1.id }, last)
            }
        }
    }
}
