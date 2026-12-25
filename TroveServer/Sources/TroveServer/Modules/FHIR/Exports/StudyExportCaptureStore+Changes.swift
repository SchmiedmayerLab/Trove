// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit


extension StudyExportCaptureStore {
    /// The content of the row `captured` as JSON.
    private var capturedMember: SQLQueryString {
        sql.dialect.name == "sqlite" ? "CAST(captured.member AS TEXT)" : "convert_from(captured.member, 'UTF8')::json"
    }

    /// The event of the event member `captured`.
    private var capturedEvent: SQLQueryString {
        let event: SQLQueryString = "(\(capturedMember) -> 'outputs' -> 0 ->> 'eventID')"
        return sql.dialect.name == "sqlite" ? event : "\(event)::uuid"
    }

    /// Finds a captured record that live eligibility now refuses, with one indexed query. A tombstone suppresses the source record
    /// across all versions. A value derived from a questionnaire response also needs its response to stay unambiguous and to keep an
    /// eligible value of its own event, which the capture's scope can leave out. A change that commits during the query can be missed.
    func requireNoClinicalRetractions(_ receipt: Receipt) async throws {
        guard receipt.hasClinicalEvents else {
            return
        }
        let retracted = try await sql.raw("""
            SELECT 1 FROM study_export_capture_members captured
            WHERE captured.job_id = \(bind: receipt.header.id) AND captured.record_id IS NOT NULL
                AND (\(ClinicalRecordStore.retracted("captured.record_id")) OR EXISTS (
                    SELECT 1 FROM clinical_event_nodes n
                    WHERE n.event_id = \(capturedEvent)
                        AND EXISTS (SELECT 1 FROM clinical_point_derivations derived WHERE derived.node_id = n.id)
                        AND NOT EXISTS (
                            SELECT 1 FROM study_data_grants g
                            WHERE g.node_id = n.id AND g.enrollment_id = captured.enrollment_id AND \(ClinicalGraphStore.disclosurePredicate)
                        )
                        AND \(capturedOutput("n.id"))
                ))
            LIMIT 1
            """)
            .first()
        guard retracted == nil else { throw ServerError.forbidden }
    }

    /// Whether the event member `captured` holds the output `node` of its event. The scope can leave out others.
    private func capturedOutput(_ node: SQLQueryString) -> SQLQueryString {
        if sql.dialect.name == "sqlite" {
            return """
                EXISTS (SELECT 1 FROM json_each(\(capturedMember), '$.outputs') output WHERE output.value ->> 'nodeID' = \(node))
                """
        }
        return """
            EXISTS (
                SELECT 1 FROM json_array_elements(\(capturedMember) -> 'outputs') output
                WHERE (output.value ->> 'nodeID')::uuid = \(node)
            )
            """
    }
}


/// The rows that the check of a clinical record reads are append-only for the server, except for stored artifacts. After rendering,
/// only a later consent, a later grant or a changed artifact can refuse a captured record that is not retracted.
/// Each statement covers the whole export. If in doubt it causes the check.
extension StudyExportCaptureStore {
    /// The events of the export.
    private func captured(_ job: UUID) -> SQLQueryString {
        """
        events AS (
            SELECT \(capturedEvent) AS event_id, captured.enrollment_id,
                CAST(\(capturedMember) ->> 'enrollmentVersion' AS BIGINT) AS enrollment_version
            FROM study_export_capture_members captured
            WHERE captured.job_id = \(bind: job) AND captured.kind = 'event'
        )
        """
    }

    func requiresClinicalCheck(_ receipt: Receipt, on database: any Database) async throws -> Bool {
        guard receipt.hasClinicalEvents else {
            return false
        }
        if try await hasUnavailableRecording(receipt.header.id) {
            return true
        }
        if try await hasWithheldDeviceUnits(receipt.header, on: database) {
            return true
        }
        return try await hasUncheckedConsent(receipt.header.id)
    }

    /// Repeats the artifact rules of ``ClinicalRecordingStore``.
    private func hasUnavailableRecording(_ job: UUID) async throws -> Bool {
        let row = try await sql.raw("""
            WITH \(captured(job))
            SELECT 1 FROM events JOIN clinical_event_nodes n ON n.event_id = events.event_id
            JOIN clinical_recording_attachments attachment ON attachment.node_id = n.id
            JOIN recording_transfer_receipts receipt ON receipt.artifact_id = attachment.artifact_id
            JOIN source_bindings source ON source.id = n.source_id
            WHERE NOT EXISTS (
                SELECT 1 FROM stored_artifacts artifact
                WHERE artifact.id = attachment.artifact_id AND artifact.state = 'retained' AND artifact.purpose = 'recording'
                    AND artifact.owner_id = source.participant_id AND artifact.participant_id = source.participant_id
                    AND artifact.source_binding_id = source.id AND artifact.study_id IS NULL AND artifact.group_id IS NULL
                    AND artifact.digest = receipt.stored_sha256 AND artifact.byte_count = receipt.stored_byte_count
            )
            LIMIT 1
            """)
            .first()
        return row != nil
    }

    /// Every grant of an event decides whether its device unit facts are released, also a grant that follows the capture.
    private func hasWithheldDeviceUnits(_ header: ExportMembership.Header, on database: any Database) async throws -> Bool {
        let publications = try await PublishedStudy.query(on: database)
            .filter(\.$study.$id == header.studyID)
            .field(\.$id)
            .field(\.$revision)
            .field(\.$collectionPolicy)
            .all()
        var disclosing: Set<UUID> = [], withholding: Set<UUID> = []
        for publication in publications {
            let id = try publication.requireID()
            switch try? publication.collectionPolicy.validatedDeviceUnitDisclosure(studyID: header.studyID, revision: publication.revision) {
            case true?: disclosing.insert(id)
            case false?: withholding.insert(id)
            case nil: break // Only the complete check can state whether an invalid policy matters.
            }
        }
        // Most studies never change this setting, so no grant can differ from the capture.
        guard disclosing.count < publications.count, withholding.count < publications.count else {
            return false
        }
        let receiving: SQLQueryString = "CAST(\(capturedMember) ->> 'receivesDeviceUnits' AS TEXT) IN ('true', '1')"
        let grants = try await sql.raw("""
            SELECT g.publication_id, MAX(CASE WHEN \(receiving) THEN 1 ELSE 0 END) AS receiving
            FROM study_export_capture_members captured JOIN clinical_event_nodes n ON n.event_id = \(capturedEvent)
            JOIN study_data_grants g ON g.node_id = n.id AND g.study_id = \(bind: header.studyID)
            WHERE captured.job_id = \(bind: header.id) AND captured.kind = 'event'
            GROUP BY g.publication_id
            """)
            .all()
        return try grants.contains { grant in
            let publication = try grant.decode(column: "publication_id", as: UUID.self)
            if withholding.contains(publication) {
                return try grant.decode(column: "receiving", as: Int.self) == 1
            }
            return !disclosing.contains(publication)
        }
    }

    /// A consent accepted after the capture ends the window of the previous one and can exclude a row of a captured recording batch.
    /// No consent is used before its time, and the clock of this server can be behind the one that accepted or captured it.
    private func hasUncheckedConsent(_ job: UUID) async throws -> Bool {
        let row = try await sql.raw("""
            WITH \(captured(job))
            SELECT 1 FROM events JOIN clinical_point_facts f ON f.event_id = events.event_id
                AND f.code_system = \(bind: FHIRRecordingProjection.formatSystem)
                AND f.code IN (\(binds: RecordingRowExtent.batchFormats.map(\.rawValue)))
            JOIN enrollment_consents consent ON consent.enrollment_id = events.enrollment_id
                AND (consent.accepted_enrollment_version > events.enrollment_version OR consent.created_at > \(bind: Date()))
            LIMIT 1
            """)
            .first()
        return row != nil
    }
}
