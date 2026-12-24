//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Fluent
import Foundation
import SQLKit
import TroveAPIServer
import TroveAPITypes


extension StudyParticipantStatusProjection {
    typealias CollectionStatus = Components.Schemas.StudyParticipantCollectionStatus
    typealias Requirement = PublishedCollectionPolicy.ResolvedRequirement

    struct Delivery {
        var last: Date?
        var unattributed = false
        var refused = 0
    }

    /// The study grant time of each output under the consent. ECG averages take the waveform's admission profile, and
    /// workout routes count for workout requirements that include them.
    private static func deliveryFacts(consentID: UUID) -> SQLQueryString {
        let workoutRoute: SQLQueryString = """
            f.profile = \(bind: FHIRRecordingProjection.profile) AND f.code_system = \(bind: FHIRRecordingProjection.formatSystem)
            AND f.code = \(bind: FHIRRecordingProjection.routeFormat)
            """
        return """
            SELECT o.node_id, o.source_id, grant_record.accepted_at, s.kind, f.source_type_identifier,
                CASE WHEN \(workoutRoute) THEN \(bind: CollectionObservationProfile.workout.rawValue)
                     WHEN f.profile = \(bind: CollectionObservationProfile.heartRate.rawValue) AND EXISTS (
                         SELECT 1 FROM clinical_point_facts waveform
                         WHERE waveform.event_id = f.event_id
                            AND waveform.profile = \(bind: CollectionObservationProfile.electrocardiogram.rawValue)
                     ) THEN \(bind: CollectionObservationProfile.electrocardiogram.rawValue)
                     ELSE f.profile END AS profile,
                CASE WHEN \(workoutRoute) THEN 1 ELSE 0 END AS is_route,
                f.effective_seconds, f.effective_fraction, f.effective_end_seconds, f.effective_end_fraction
            FROM eligible o
            JOIN study_data_grants grant_record ON grant_record.node_id = o.node_id AND grant_record.enrollment_id = o.enrollment_id
                AND grant_record.consent_id = \(bind: consentID)
            JOIN clinical_point_facts f ON f.node_id = o.node_id
            JOIN source_bindings s ON s.id = o.source_id
            """
    }

    private static func status(
        _ requirement: Requirement, level: CollectionRequirement.Level, evidence: CollectionWindowEvidence, now: Date
    ) -> CollectionStatus {
        let outcome = evidence.outcome(now: now)
        var acceptedThrough: Date?
        var history: ProviderHistoryState?
        if case let .provider(accepted, retained, _) = evidence.source {
            acceptedThrough = accepted
            history = retained
        }
        return .init(
            sourceKind: requirement.sourceKind == .serverWorker ? .serverWorker : .participantApp,
            sourceTypeIdentifier: requirement.sourceTypeIdentifier,
            profile: requirement.profile,
            requirement: level == .optional ? .optional : .required,
            expectedFrom: requirement.start,
            expectedUntil: evidence.end,
            state: outcome.state,
            failure: outcome.failure,
            lastDeliveryAt: evidence.lastDelivery,
            acceptedThrough: acceptedThrough,
            history: history.map(Components.Schemas.ProviderHistoryState.init),
            refusedRecords: evidence.refused
        )
    }

    func collectionStatus(
        enrollment: Enrollment, adoption: ConsentCollectionTimeline.Window, publication: PublishedStudy, collectionClosedAt: Date?, now: Date
    ) async throws -> [CollectionStatus] {
        let acceptance = adoption.acceptance
        let policy = publication.collectionPolicy
        let levels = try policy.validatedRequirements(studyID: studyID, revision: acceptance.revision).map(\.requirement)
        let requirements = try policy.resolvedRequirements(
            studyID: studyID,
            revision: acceptance.revision,
            acceptedAt: acceptance.acceptedAt,
            scope: acceptance.collectionScope,
            adoptionEnd: adoption.end
        )
        guard levels.count == requirements.count else { throw ConsentCollectionTimeline.inconsistent }
        // Closing data collection ends every window: the study admits no later data.
        let ends = requirements.map { requirement in
            [requirement.end, collectionClosedAt].compactMap(\.self).min().map { max(requirement.start, $0) }
        }
        let enrollmentID = try enrollment.requireID()
        let deliveries = try await self.deliveries(
            enrollmentID: enrollmentID, consentID: acceptance.consentID, requirements: requirements, ends: ends, now: now
        )
        var sources = CollectionSourceEvidence(
            database: database,
            sql: sql,
            participantID: enrollment.$participant.id,
            enrollmentID: enrollmentID,
            studyID: studyID,
            isCollected: collectionClosedAt == nil,
            now: now
        )
        var result: [CollectionStatus] = []
        for (index, requirement) in requirements.enumerated() {
            try Task.checkCancellation()
            let delivery = deliveries[index] ?? .init()
            let scanEnd = min(ends[index] ?? now, now)
            // A window that has not started discloses nothing about its source.
            let source: CollectionWindowEvidence.Source = requirement.start < scanEnd
                ? try await sources.evidence(for: requirement)
                : .unknown
            let evidence = CollectionWindowEvidence(
                start: requirement.start,
                end: ends[index],
                lastDelivery: delivery.last,
                unattributed: delivery.unattributed,
                refused: delivery.refused,
                source: source
            )
            result.append(Self.status(requirement, level: levels[index], evidence: evidence, now: now))
        }
        return result
    }

    /// The latest current, study-visible output and the refused records of each started window, under the adopted consent.
    private func deliveries(
        enrollmentID: UUID, consentID: UUID, requirements: [Requirement], ends: [Date?], now: Date
    ) async throws -> [Int: Delivery] {
        let values = try requirements.enumerated().compactMap { index, requirement -> SQLQueryString? in
            let end = min(ends[index] ?? now, now)
            return requirement.start < end ? try selector(index: index, requirement: requirement, end: end) : nil
        }
        guard !values.isEmpty else {
            return [:]
        }
        let windows: SQLQueryString = """
            requirements (
                ordinal, profile, kind, token, registration_id, routes,
                lower_seconds, lower_fraction, upper_seconds, upper_fraction, lower_at, upper_at
            ) AS (VALUES \(values.joined(separator: ", ")))
            """
        let eligible = StudyDataQuery.eligibleOutputs(
            studyID: studyID, versions: .current, on: sql, matching: "e.id = \(bind: enrollmentID) AND g.consent_id = \(bind: consentID)"
        )
        let sqlite = sql.dialect.name == "sqlite"
        let collation = sqlite ? "BINARY" : "C"
        let registration: SQLQueryString = sqlite ? "hex(q.registration_id)" : "CAST(q.registration_id AS TEXT)"
        // One provider source serves every registration of its provider for the participant. An output counts for a
        // registration with a connection on its source; one that fits windows of several registrations stays unattributed.
        let delivered = try await sql.raw("""
            WITH \(windows), eligible AS (\(eligible)), candidates AS (\(Self.deliveryFacts(consentID: consentID))),
            possible AS (
                SELECT q.ordinal, d.node_id, d.accepted_at, \(registration) AS registration
                FROM candidates d JOIN requirements q ON \(deliveryMatch(collation: collation))
            ), routes AS (
                SELECT possible.*,
                    COALESCE(MIN(registration) OVER (PARTITION BY node_id), '') AS lowest,
                    COALESCE(MAX(registration) OVER (PARTITION BY node_id), '') AS highest
                FROM possible
            )
            SELECT ordinal, MAX(CASE WHEN lowest = highest THEN accepted_at END) AS last_delivery,
                MAX(CASE WHEN lowest <> highest THEN accepted_at END) AS unattributed
            FROM routes GROUP BY ordinal
            """)
            .all()
        var result: [Int: Delivery] = [:]
        for row in delivered {
            let ordinal = try row.decode(column: "ordinal", as: Int.self)
            result[ordinal, default: .init()].last = try row.decode(column: "last_delivery", as: Date?.self)
            result[ordinal, default: .init()].unattributed = try row.decode(column: "unattributed", as: Date?.self) != nil
        }
        for (ordinal, count) in try await refusals(windows: windows, enrollmentID: enrollmentID, consentID: consentID, collation: collation) {
            result[ordinal, default: .init()].refused = count
        }
        return result
    }

    /// Records of each window that collection refused for this consent, attributed by the omission's own provider connection.
    private func refusals(windows: SQLQueryString, enrollmentID: UUID, consentID: UUID, collation: String) async throws -> [Int: Int] {
        let refused = try await sql.raw("""
            WITH \(windows)
            SELECT q.ordinal, COUNT(DISTINCT o.id) AS refused
            FROM collection_omissions o
            JOIN collection_omission_targets t ON t.omission_id = o.id AND t.participant_id = o.participant_id
            JOIN source_bindings s ON s.id = o.source_id AND s.participant_id = o.participant_id
            LEFT JOIN provider_connections pc ON pc.id = o.provider_connection_id AND pc.source_id = o.source_id
            JOIN requirements q ON o.profile COLLATE \(ident: collation) = q.profile AND s.kind = q.kind
                AND (pc.registration_id = q.registration_id OR (o.provider_connection_id IS NULL AND q.registration_id IS NULL))
                AND o.source_type_identifier COLLATE \(ident: collation) = q.token
                AND o.effective_start < q.upper_at
                AND (CASE WHEN o.effective_end > o.effective_start THEN o.effective_end > q.lower_at ELSE o.effective_start >= q.lower_at END)
            WHERE t.study_id = \(bind: studyID) AND t.enrollment_id = \(bind: enrollmentID) AND t.consent_id = \(bind: consentID)
                AND o.kind = 'record-refused'
            GROUP BY q.ordinal
            """)
            .all()
        return try Dictionary(uniqueKeysWithValues: refused.map {
            (try $0.decode(column: "ordinal", as: Int.self), try $0.decode(column: "refused", as: Int.self))
        })
    }

    private func selector(index: Int, requirement: Requirement, end: Date) throws -> SQLQueryString {
        let lower = try RecordedInstant(authorityDate: requirement.start)
        let upper = try RecordedInstant(authorityDate: end)
        let sqlite = sql.dialect.name == "sqlite"
        let registration: SQLQueryString = sqlite
            ? "\(bind: requirement.providerRegistrationID)"
            : "CAST(\(bind: requirement.providerRegistrationID) AS UUID)"
        let lowerAt: SQLQueryString = sqlite ? "\(bind: requirement.start)" : "CAST(\(bind: requirement.start) AS TIMESTAMPTZ)"
        let upperAt: SQLQueryString = sqlite ? "\(bind: end)" : "CAST(\(bind: end) AS TIMESTAMPTZ)"
        return """
            (CAST(\(bind: index) AS INTEGER), CAST(\(bind: requirement.profile) AS TEXT), CAST(\(bind: requirement.sourceKind.rawValue) AS TEXT),
             CAST(\(bind: requirement.sourceTypeIdentifier) AS TEXT), \(registration), CAST(\(bind: requirement.includeWorkoutRoutes ? 1 : 0) AS INTEGER),
             CAST(\(bind: lower.seconds) AS BIGINT), CAST(\(bind: lower.fraction) AS TEXT),
             CAST(\(bind: upper.seconds) AS BIGINT), CAST(\(bind: upper.fraction) AS TEXT), \(lowerAt), \(upperAt))
            """
    }

    /// Mirrors admission: the exact source kind, a provider registration connected to the source, the exact stream, and a measurement
    /// that the window selects.
    private func deliveryMatch(collation: String) -> SQLQueryString {
        let start: SQLQueryString = "(d.effective_seconds, d.effective_fraction COLLATE \(ident: collation))"
        let end: SQLQueryString = "(d.effective_end_seconds, d.effective_end_fraction COLLATE \(ident: collation))"
        let lower: SQLQueryString = "(q.lower_seconds, q.lower_fraction)"
        let upper: SQLQueryString = "(q.upper_seconds, q.upper_fraction)"
        return """
            d.kind = q.kind AND d.profile COLLATE \(ident: collation) = q.profile
            AND (q.registration_id IS NULL OR EXISTS (
                SELECT 1 FROM provider_connections pc WHERE pc.source_id = d.source_id AND pc.registration_id = q.registration_id
            ))
            AND (d.is_route = 0 OR q.routes = 1)
            AND (d.source_type_identifier COLLATE \(ident: collation) = q.token
                 OR (d.is_route = 1 AND q.token = \(bind: CollectionObservationProfile.workout.nativeSourceTypeIdentifier)))
            AND \(start) < \(upper)
            AND (CASE WHEN d.effective_end_seconds IS NOT NULL AND \(end) > \(start) THEN \(end) > \(lower) ELSE \(start) >= \(lower) END)
            """
    }
}
