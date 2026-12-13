//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Crypto
import Fluent
import Foundation
import SQLKit
import TroveAPIServer


/// Loads one bounded custody record at a time under StudyDataQuery's locks. No result from
/// this store may leave the server before researcher authorization and audit commit.
struct StudyDataExportStore {
    struct ProjectedRecord {
        let id: UUID
        let projection: StudyExportProjection
        let outputs: [Components.Schemas.StudyDataOutput]
    }

    static let maximumResponseBytes = StudyExportLimits.maximumPageBytes

    let database: any Database
    var limits: StudyExportLimits = .standard

    static func validateRetainedRecord(
        bytes: Data, digest: String, validator: String, recordings: [ClinicalRecordingAttachment] = []
    ) throws -> ValidatedExchangeEvent {
        guard !bytes.isEmpty, bytes.count <= FHIRValidationClient.maximumBytes, !validator.isEmpty,
              SHA256.hash(data: bytes).map({ String(format: "%02x", $0) }).joined() == digest else {
            throw ServerError.internalServerError("Study data integrity check failed")
        }
        do {
            return try FHIRPointProjection.project(validatedBytes: bytes, validatorIdentity: validator, recordings: recordings)
        } catch {
            throw ServerError.internalServerError("Study data projection is unavailable")
        }
    }

    func page(
        studyID: UUID,
        versions: StudyDataQuery.Versions,
        evidence: StudyDataFence,
        recordedAt: Date = Date()
    ) async throws -> Components.Schemas.StudyDataPage {
        var records: [Components.Schemas.StudyDataRecord] = []
        // Reserve the bounded page envelope and record-array punctuation before retaining records.
        var encodedBytes = 1024
        try await forEachRecord(studyID: studyID, versions: versions, evidence: evidence, recordedAt: recordedAt) { _, projected in
            guard projected.projection.count <= StudyPointExport.maximumEntries else { throw StudyProjectionJSON.Failure.outputTooLarge }
            let bytes = try projected.projection.encoded(maximumBytes: limits.bundleBytes)
            let record = Components.Schemas.StudyDataRecord(
                id: projected.id.uuidString, bundleBase64: bytes.base64EncodedString(), outputs: projected.outputs
            )
            let size = try JSONEncoder().encode(record).count
            guard size <= limits.pageBytes - encodedBytes else { throw StudyProjectionJSON.Failure.outputTooLarge }
            encodedBytes += size
            records.append(record)
        }
        let page = Components.Schemas.StudyDataPage(
            id: UUID().uuidString,
            studyId: studyID.uuidString,
            versions: versions == .current ? .current : .history,
            policy: .studyPointViewV1,
            records: records,
            nextBefore: evidence.page.nextBefore?.uuidString
        )
        guard try JSONEncoder().encode(page).count <= limits.pageBytes else { throw StudyProjectionJSON.Failure.outputTooLarge }
        return page
    }

    /// Visits logical records in fence order without assembling a response page.
    nonisolated(nonsending) func forEachRecord(
        studyID: UUID,
        versions: StudyDataQuery.Versions,
        evidence: StudyDataFence,
        recordedAt: Date,
        consume: ([StudyDataQuery.Output], ProjectedRecord) throws -> Void
    ) async throws {
        guard database.inTransaction else { throw AuditError.transactionRequired }
        let grouped = Dictionary(grouping: evidence.page.outputs, by: \.eventID)
        var visited: Set<UUID> = []
        let receiving = try await StudyDeviceUnitDisclosure.receivingEvents(
            Set(evidence.page.outputs.map(\.eventID)), studyID: studyID, on: database
        )
        for output in evidence.page.outputs where visited.insert(output.eventID).inserted {
            try Task.checkCancellation()
            guard let outputs = grouped[output.eventID] else { throw ServerError.unexpectedError }
            let record = try await record(
                studyID: studyID,
                versions: versions,
                outputs: outputs,
                evidence: evidence,
                recordedAt: recordedAt,
                receivesDeviceUnitIdentifiers: receiving.contains(output.eventID)
            )
            try consume(outputs, record)
        }
    }

    // swiftlint:disable:next function_parameter_count
    private func record(
        studyID: UUID,
        versions: StudyDataQuery.Versions,
        outputs: [StudyDataQuery.Output],
        evidence: StudyDataFence,
        recordedAt: Date,
        receivesDeviceUnitIdentifiers: Bool
    ) async throws -> ProjectedRecord {
        guard let first = outputs.first, outputs.allSatisfy({ $0.enrollmentID == first.enrollmentID && $0.eventID == first.eventID }),
              let enrollment = evidence.enrollments.first(where: { $0.id == first.enrollmentID }) else { throw ServerError.unexpectedError }
        let nodes = Dictionary(uniqueKeysWithValues: outputs.map { ($0.nodeID, $0) })
        let identities = StudyDataIdentifiers(studyID: studyID)
        let ordered = evidence.grants.filter { nodes[$0.nodeID] != nil }.sorted {
            ($0.nodeID.uuidString, $0.revision, $0.id.uuidString) < ($1.nodeID.uuidString, $1.revision, $1.id.uuidString)
        }
        let grants = try ordered.map { grant in
            guard let output = nodes[grant.nodeID], grant.enrollmentID == first.enrollmentID else { throw ServerError.unexpectedError }
            return try StudyPointExport.Grant(
                id: grant.id,
                outputFullURL: output.fullURL,
                enrollment: identities.enrollment(id: grant.enrollmentID, revision: grant.revision)
            )
        }
        let event = try await retainedEvent(id: first.eventID, forStudyDisclosure: true)
        if let lineage = event.frozenTaskLineage {
            guard Set(ordered.map(\.nodeID)) == Set(outputs.map(\.nodeID)) else { throw ServerError.forbidden }
            try lineage.requireScope(outputs: outputs, grants: ordered, study: studyID)
        }
        for grant in ordered {
            guard let output = nodes[grant.nodeID] else { throw ServerError.unexpectedError }
            // A grant that lacks row proof fails the page; it is never silently narrowed or released.
            try await StudyDataQuery(database: database).requireEveryRowSelected(
                event, output: output, grant: grant, studyID: studyID, otherwise: .internalServerError("Study data is unavailable")
            )
        }
        let recordingURLs = Self.recordingURLs(event, studyID: studyID, versions: versions) { address in
            grants.first { $0.outputFullURL == address }?.id
        }
        var context = try identities.context(enrollmentID: enrollment.id, endsAt: enrollment.endsAt, recordedAt: recordedAt)
        context.filtersClinicalOutputs = event.frozenTaskLineage != nil
        let result = try StudyPointExport.build(
            event,
            grants: grants,
            context: context,
            receivesDeviceUnitIdentifiers: receivesDeviceUnitIdentifiers,
            recordingURLs: recordingURLs
        )
        return try Self.record(result, outputs: outputs)
    }

    func retainedEvent(id: UUID, forStudyDisclosure: Bool = false) async throws -> ValidatedExchangeEvent {
        guard database.inTransaction else { throw AuditError.transactionRequired }
        guard let sql = database as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
        let row: any SQLRow
        if forStudyDisclosure {
            let retained = try await FrozenTaskObservationLineage.retained(eventID: id, on: sql)
            if let lineage = retained.lineage {
                let bytes = try retained.row.decode(column: "raw_bytes", as: Data.self)
                return try FHIRPointProjection.project(frozen: bytes, lineage: lineage)
            }
            row = retained.row
        } else {
            guard let generic = try await sql.raw("SELECT raw_bytes, raw_sha256, validator_identity FROM clinical_events WHERE id = \(bind: id)").first()
            else { throw ServerError.internalServerError("Study data is unavailable") }
            row = generic
        }
        let bytes = try row.decode(column: "raw_bytes", as: Data.self)
        let digest = try row.decode(column: "raw_sha256", as: String.self)
        let validator = try row.decode(column: "validator_identity", as: String.self)
        let recordings = try await ClinicalRecordingStore.retained(eventID: id, on: database)
        return try Self.validateRetainedRecord(bytes: bytes, digest: digest, validator: validator, recordings: recordings)
    }
}


extension StudyDataExportStore {
    /// Each recording links through the grant that `grant` selects for its output.
    static func recordingURLs(
        _ event: ValidatedExchangeEvent, studyID: UUID, versions: StudyDataQuery.Versions, grant: (String) -> UUID?
    ) -> [String: String] {
        var recordingURLs: [String: String] = [:]
        for attachment in event.recordings {
            let address = attachment.declaration.output.fullURL
            guard let id = grant(address) else { continue }
            recordingURLs[address] = StudyRecordingLocation.path(studyID: studyID, grantID: id, versions: versions)
        }
        return recordingURLs
    }

    static func record(_ result: StudyPointExport.Result, outputs: [StudyDataQuery.Output]) throws -> ProjectedRecord {
        let lineage = Dictionary(uniqueKeysWithValues: result.sourceEntries.map { ($0.originalFullURL, $0) })
        let selected: [Components.Schemas.StudyDataOutput] = try outputs.map { output in
            guard let entry = lineage[output.fullURL] else { throw ServerError.unexpectedError }
            return .init(fullUrl: entry.derivedFullURL, isCurrent: output.isCurrent, sourceProfiles: entry.sourceProfiles)
        }
        return .init(id: result.id, projection: result.projection, outputs: selected)
    }
}
