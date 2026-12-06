// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit
@testable import TroveServer


/// The renderer that preceded paged archive execution. It retains every verified grant of an event and builds
/// the record from the complete grant list, so tests can compare its bytes with production.
enum CompleteRecordRenderer {
    static func render(
        _ receipt: StudyExportCaptureStore.Receipt,
        service: StudyService,
        actor: AuthContext,
        on database: any Database,
        record: ([StudyDataQuery.Output], StudyDataExportStore.ProjectedRecord, [UUID: [Int]]) throws -> Void
    ) async throws -> AuthorizedExport {
        guard let sql = database as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
        let header = receipt.header
        var verified: [StudyDataFence.Grant] = []
        return try await service.authorizeExport(receipt, actor: actor, on: database, sql: sql) { event, retained, grants, last in
            verified.append(contentsOf: grants)
            guard last else {
                return
            }
            defer { verified = [] }
            let projected = try project(event, retained: retained, grants: verified, header: header)
            let revisions = Dictionary(grouping: verified, by: \.nodeID).mapValues { $0.map(\.revision).sorted() }
            try record(event.outputs, projected, revisions)
        }
    }

    private static func project(
        _ event: StudyExportCaptureStore.Event,
        retained: ValidatedExchangeEvent,
        grants verified: [StudyDataFence.Grant],
        header: ExportMembership.Header
    ) throws -> StudyDataExportStore.ProjectedRecord {
        let first = event.outputs[0]
        let nodes = Dictionary(uniqueKeysWithValues: event.outputs.map { ($0.nodeID, $0) })
        let identities = StudyDataIdentifiers(studyID: header.studyID)
        let ordered = verified.sorted {
            ($0.nodeID.uuidString, $0.revision, $0.id.uuidString) < ($1.nodeID.uuidString, $1.revision, $1.id.uuidString)
        }
        let grants = try ordered.map { grant in
            guard let output = nodes[grant.nodeID] else { throw ServerError.unexpectedError }
            return try StudyPointExport.Grant(
                id: grant.id, outputFullURL: output.fullURL, enrollment: identities.enrollment(id: grant.enrollmentID, revision: grant.revision)
            )
        }
        let versions: StudyDataQuery.Versions = header.versions == .history ? .history : .current
        let recordingURLs = StudyDataExportStore.recordingURLs(retained, studyID: header.studyID, versions: versions) { address in
            grants.first { $0.outputFullURL == address }?.id
        }
        var context = try identities.context(enrollmentID: first.enrollmentID, endsAt: event.enrollmentEnd, recordedAt: header.capturedAt)
        context.projectionIdentity = StudyProjectionIdentity(captureSeed: header.projectionSeed, event: first.eventID)
        context.filtersClinicalOutputs = true
        let result = try StudyPointExport.build(
            retained,
            grants: grants,
            context: context,
            receivesDeviceUnitIdentifiers: event.receivesDeviceUnits,
            recordingURLs: recordingURLs
        )
        return try StudyDataExportStore.record(result, outputs: event.outputs)
    }
}
