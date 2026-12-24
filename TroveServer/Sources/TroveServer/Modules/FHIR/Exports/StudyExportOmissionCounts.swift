// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import GroveFHIRContract
import SQLKit
import Synchronization


/// A sealed member identifies one reason on one accepted omission target.
struct StudyExportOmissionEvidence: Encodable, Sendable {
    // Captured reasons are checked against the registry used to retain them.
    // New native admission also checks which stream can produce each diagnostic.
    private static let healthKitFieldLocations: [ExchangeGraphRule: Set<String>] = [
        .mobileOmissionSourceOffset: ["Observation.effectiveDateTime", "Observation.effectivePeriod.start", "Observation.effectivePeriod.end"],
        .mobileOmissionUnmodeledMetadata: ["HKSample.metadata", "HKAttachment.metadata"],
        .mobileOmissionRecordingMethod: ["Observation.extension"]
    ]

    private static let healthKitRefusalLocations: [ExchangeGraphRule: Set<String>] = [
        .healthkitInputComponentRequiresCorrelation: ["HKSample.sampleType"],
        .healthkitInputEcgEvidence: ["HKElectrocardiogram"],
        .healthkitInputSourceApplicationInvalid: ["HKSourceRevision.source.bundleIdentifier"],
        .mobileInputValueShapeInvalid: ["HKSample.value", "HKSample.metadata"],
        .mobileInputValueOutsideDomain: ["HKSample.value"],
        .mobileInputUnsupportedSourceValue: ["HKSample.value", "HKSample.metadata"],
        .mobileInputRequiredMetadataMissing: ["HKSample.metadata", "HKWorkout.workoutActivities.endDate"],
        .mobileInputRequiredComponentMissing: ["HKCorrelation.objects"],
        .mobileInputEffectivePeriodInvalid: ["HKSample.startDate"],
        .mobileInputEmptyRecordingSeries: ["HKSample"],
        .mobileInputRecordingPayloadTooLarge: ["HKSample"]
    ]

    let omissionID: UUID
    let consentID: UUID
    let reasonOrdinal: Int
    let enrollmentID: UUID
    let participantID: UUID
    let publicationID: UUID
    let revision: Int
    let sourceID: UUID
    let providerConnectionID: UUID?
    let producer: SourceKind
    let repository: SourceRepositoryKind
    let contentSHA256: String
    let effectiveStart: Date
    let effectiveEnd: Date?
    let receivedAt: Date
    let acceptedAt: Date
    let reason: StudyExportOmissionCounts.Reason
    let location: String

    init(row: any SQLRow) throws {
        omissionID = try row.decode(column: "omission_id", as: UUID.self)
        consentID = try row.decode(column: "consent_id", as: UUID.self)
        reasonOrdinal = try row.decode(column: "reason_ordinal", as: Int.self)
        enrollmentID = try row.decode(column: "enrollment_id", as: UUID.self)
        participantID = try row.decode(column: "participant_id", as: UUID.self)
        publicationID = try row.decode(column: "publication_id", as: UUID.self)
        revision = try row.decode(column: "revision", as: Int.self)
        sourceID = try row.decode(column: "source_id", as: UUID.self)
        providerConnectionID = try row.decode(column: "provider_connection_id", as: UUID?.self)
        producer = try row.decode(column: "producer", as: SourceKind.self)
        repository = try row.decode(column: "repository_kind", as: SourceRepositoryKind.self)
        contentSHA256 = try row.decode(column: "content_sha256", as: String.self)
        effectiveStart = try row.decode(column: "effective_start", as: Date.self)
        effectiveEnd = try row.decode(column: "effective_end", as: Date?.self)
        receivedAt = try row.decode(column: "received_at", as: Date.self)
        acceptedAt = try row.decode(column: "accepted_at", as: Date.self)
        reason = try .init(row: row)
        location = try row.decode(column: "location", as: String.self)
    }

    private static func recognizesHealthKitReason(_ reason: StudyExportOmissionCounts.Reason, at location: String) -> Bool {
        let locations = reason.kind == .recordRefused ? healthKitRefusalLocations : healthKitFieldLocations
        guard let rule = ExchangeGraphRule(rawValue: reason.code) else {
            return false
        }
        // A clinical record kept without one of its stored files names that file.
        if reason.kind != .recordRefused, [.mobileInputRecordingPayloadTooLarge, .mobileInputEmptyRecordingSeries].contains(rule) {
            return CollectionOmissionEntry.isAttachmentLocation(location)
        }
        return locations[rule]?.contains(location) == true
    }

    func requireRegisteredReason() throws {
        let registered = switch (producer, repository) {
        case (.participantApp, .healthKit):
            providerConnectionID == nil
                && Self.recognizesHealthKitReason(reason, at: location)
        case (.serverWorker, .withings):
            // The receipt's composite foreign key binds this historical connection to its source and participant.
            providerConnectionID != nil && WithingsConversion.OmissionCode(rawValue: reason.code) != nil
        default:
            false
        }
        guard registered else { throw ServerError.unexpectedError }
    }
}


enum StudyExportOmissionCounts {
    struct Reason: Encodable, Sendable {
        let profile: String
        let sourceTypeIdentifier: String
        let kind: CollectionOmissionEntry.Kind
        let code: String

        init(row: any SQLRow) throws {
            profile = try row.decode(column: "profile", as: String.self)
            sourceTypeIdentifier = try row.decode(column: "source_type_identifier", as: String.self)
            kind = try row.decode(column: "kind", as: CollectionOmissionEntry.Kind.self)
            code = try row.decode(column: "code", as: String.self)
        }
    }

    private static func eligible(
        _ header: ExportMembership.Header, scope: ExportScope, through watermark: Int64, on sql: any SQLDatabase
    ) -> SQLQueryString {
        let capturedAt = header.capturedAt
        return """
            FROM collection_omission_targets t
            JOIN collection_omissions f ON f.id = t.omission_id AND f.participant_id = t.participant_id
            JOIN collection_omission_reasons r ON r.omission_id = t.omission_id
            JOIN source_bindings s ON s.id = f.source_id AND s.participant_id = f.participant_id
            JOIN enrollments e ON e.id = t.enrollment_id AND e.study_id = t.study_id AND e.participant_id = t.participant_id
            JOIN enrollment_consents c ON c.id = t.consent_id AND c.enrollment_id = e.id AND c.revision = t.revision
            JOIN published_studies p ON p.id = t.publication_id AND p.study_id = t.study_id AND p.revision = t.revision
            WHERE t.study_id = \(bind: header.studyID) AND t.admission_ordinal <= \(bind: watermark)
                AND (e.withdrawn_at IS NULL OR e.withdrawn_at > \(bind: capturedAt))
                AND f.received_at <= \(bind: capturedAt) AND t.accepted_at <= \(bind: capturedAt)
                AND f.effective_start <= \(bind: capturedAt) AND COALESCE(f.effective_end, f.effective_start) <= \(bind: capturedAt)
                AND (\(scope.omissionPredicate(on: sql)))
            """
    }

    /// The study/omission index bounds the scan. Target and reason primary keys break ties within an omission.
    static func page(
        _ header: ExportMembership.Header,
        scope: ExportScope,
        through watermark: Int64,
        after: StudyExportOmissionEvidence?,
        on sql: any SQLDatabase,
        limit: Int = 128
    ) async throws -> [StudyExportOmissionEvidence] {
        let order: SQLQueryString = "t.omission_id, t.consent_id, r.ordinal"
        let continuation: SQLQueryString = after.map {
            """
            AND t.omission_id >= \(bind: $0.omissionID)
            AND (\(order)) > (\(bind: $0.omissionID), \(bind: $0.consentID), \(bind: $0.reasonOrdinal))
            """
        } ?? ""
        return try await sql.raw("""
            SELECT t.omission_id, t.consent_id, r.ordinal AS reason_ordinal, t.enrollment_id, t.participant_id,
                t.publication_id, t.revision, f.source_id, f.provider_connection_id, s.kind AS producer, s.repository_kind,
                f.content_sha256, f.effective_start, f.effective_end, f.received_at, t.accepted_at,
                f.profile, f.source_type_identifier, f.kind, r.code, r.location
            \(eligible(header, scope: scope, through: watermark, on: sql)) \(continuation)
            ORDER BY \(order)
            LIMIT \(bind: limit)
            """)
            .all()
            .map(StudyExportOmissionEvidence.init(row:))
    }

    /// Aggregate only verified capture members. Keep the grouped result in the database and stream it to the spool.
    static func render(
        jobID: UUID, on sql: any SQLDatabase, consume: @escaping @Sendable (Reason, Int64) throws -> Void
    ) async throws -> Int64 {
        let sqlite = sql.dialect.name == "sqlite"
        let json: SQLQueryString = sqlite ? "CAST(member AS TEXT)" : "convert_from(member, 'UTF8')::jsonb"
        let collation = sqlite ? "BINARY" : "C"
        let sealed: SQLQueryString = """
            WITH sealed AS (
                SELECT \(json) AS evidence FROM study_export_capture_members
                WHERE job_id = \(bind: jobID) AND kind = 'omission-evidence'
            )
            """
        let failure = Mutex<(any Error)?>(nil)
        let grouped = sql.raw("""
            \(sealed)
            SELECT (evidence -> 'reason' ->> 'profile') COLLATE \(ident: collation) AS profile,
                (evidence -> 'reason' ->> 'sourceTypeIdentifier') COLLATE \(ident: collation) AS source_type_identifier,
                (evidence -> 'reason' ->> 'kind') COLLATE \(ident: collation) AS kind,
                (evidence -> 'reason' ->> 'code') COLLATE \(ident: collation) AS code,
                COUNT(DISTINCT evidence ->> 'omissionID') AS count
            FROM sealed
            GROUP BY 1, 2, 3, 4 ORDER BY 1, 2, 3, 4
            """)
        try await grouped.run { row in
            failure.withLock { stored in
                guard stored == nil else {
                    return
                }
                do {
                    try Task.checkCancellation()
                    try consume(Reason(row: row), row.decode(column: "count", as: Int64.self))
                } catch {
                    stored = error
                }
            }
        }
        if let error = failure.withLock({ $0 }) { throw error }
        guard let total = try await sql.raw("\(sealed) SELECT COUNT(DISTINCT evidence ->> 'omissionID') AS total FROM sealed").first() else {
            throw ServerError.unexpectedError
        }
        return try total.decode(column: "total", as: Int64.self)
    }
}
