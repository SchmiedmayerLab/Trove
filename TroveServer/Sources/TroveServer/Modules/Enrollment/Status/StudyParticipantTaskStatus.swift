//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import SQLKit
import TroveAPIServer


private struct StatusTaskWindows {
    let due: SQLQueryString
    let abandoned: SQLQueryString
    let paused: SQLQueryString
    let asOf: Date
    let ended: Bool
}


/// The study lifecycle facts that remove work from the denominator: closed data collection and pauses.
struct StatusTaskLifecycle {
    let collectionClosedAt: Date?
    /// Ended pauses and, while the study is paused, the current one without an end.
    let pauses: [(start: Date, end: Date?)]
}


extension StudyParticipantStatusProjection {
    /// Work due during a pause is cancelled unless a session started it, as reconciliation does once the pause ends.
    private static func paused(_ pauses: [(start: Date, end: Date?)], asOf: Date) -> SQLQueryString {
        guard !pauses.isEmpty else {
            return "FALSE"
        }
        let ranges: [SQLQueryString] = pauses.map { pause in
            // The current pause covers work that is already due; later work stays upcoming until a resume or closure.
            pause.end.map { "(t.due_at >= \(bind: pause.start) AND t.due_at < \(bind: $0))" }
                ?? "(t.due_at >= \(bind: pause.start) AND t.due_at <= \(bind: asOf))"
        }
        return "((\(ranges.joined(separator: " OR "))) AND NOT EXISTS (SELECT 1 FROM task_sessions ts WHERE ts.task_id = t.id))"
    }

    func taskStatus(
        enrollment: Enrollment, timeline: [ConsentCollectionTimeline.Window], lifecycle: StatusTaskLifecycle, now: Date
    ) async throws -> Components.Schemas.StudyParticipantTaskStatus {
        let enrollmentID = try enrollment.requireID()
        let adoptionRows: [SQLQueryString] = timeline.map { window in
            let acceptance = window.acceptance
            let publication = acceptance.publicationID.uuidString.lowercased()
            let consent = acceptance.consentID.uuidString.lowercased()
            return "(CAST(\(bind: publication) AS TEXT), CAST(\(bind: consent) AS TEXT), CAST(\(bind: acceptance.revision) AS INTEGER))"
        }
        // The enrollment end and closed data collection both end the counted period. Only closure removes the work, without a version.
        let endedAt = [enrollment.endsAt, lifecycle.collectionClosedAt].compactMap(\.self).filter { $0 <= now }.min()
        let asOf = endedAt ?? now
        // Work scheduled at or after the end is never due.
        let due: SQLQueryString = endedAt.map { "t.due_at < \(bind: $0)" } ?? "t.due_at <= \(bind: now)"
        let abandoned: SQLQueryString = endedAt.map { "t.due_at >= \(bind: $0)" } ?? "FALSE"
        let closure = enrollment.taskClosureBase
        guard closure.map({ endedAt != nil && $0 >= 0 && $0 <= Int64.max / 2 }) ?? true else {
            throw TaskOutcomeProjection.conflictingEvidence
        }
        let query = taskAggregate(
            adoptionRows: adoptionRows,
            enrollmentID: enrollmentID,
            windows: .init(due: due, abandoned: abandoned, paused: Self.paused(lifecycle.pauses, asOf: asOf), asOf: asOf, ended: endedAt != nil),
            completion: completionEvidence(now: now),
            closed: closure != nil
        )
        guard let row = try await sql.raw(query).first() else { throw ServerError.unexpectedError }
        let watermark = try row.decode(column: "watermark", as: Int64.self)
        let assignedThrough = try row.decode(column: "assigned_through", as: Date?.self)
        guard try row.decode(column: "invalid_history", as: Int.self) == 0,
              try row.decode(column: "duplicate_versions", as: Int.self) == 0,
              closure.map({ $0 == watermark }) ?? true else {
            throw TaskOutcomeProjection.conflictingEvidence
        }
        let completed = try row.decode(column: "completed", as: Int.self)
        let late = try row.decode(column: "completed_late", as: Int.self)
        return try .init(
            // A closed stream ends with its closure removals, which the participant stream numbers after the base.
            watermark: closure.map { $0 * 2 } ?? watermark,
            computedThrough: asOf,
            assignedThrough: assignedThrough,
            due: row.decode(column: "due", as: Int.self),
            completedDue: row.decode(column: "completed_due", as: Int.self),
            completed: completed,
            completedOnTime: completed - late,
            completedLate: late,
            missed: row.decode(column: "missed", as: Int.self),
            open: row.decode(column: "open", as: Int.self),
            failed: row.decode(column: "failed", as: Int.self),
            excused: row.decode(column: "excused", as: Int.self),
            cancelled: row.decode(column: "cancelled", as: Int.self),
            upcoming: row.decode(column: "upcoming", as: Int.self)
        )
    }

    /// Counts normalized assignment columns and immutable outcomes in one set-based pass. Study closure stamps
    /// removal time without assigning removal versions. Only a versioned removal can supersede an earlier terminal outcome.
    private func taskAggregate(
        adoptionRows: [SQLQueryString],
        enrollmentID: UUID,
        windows: StatusTaskWindows,
        completion: (valid: SQLQueryString, late: SQLQueryString),
        closed: Bool
    ) -> SQLQueryString {
        """
        WITH adopted(publication_id, consent_id, revision) AS (VALUES \(adoptionRows.joined(separator: ", "))),
        evidence AS (
            SELECT t.due_at, t.assigned_version, t.invalidated_version, \(TaskOutcomeProjection.version) AS outcome_version,
                CASE WHEN \(windows.due) THEN 1 ELSE 0 END AS is_due,
                CASE
                    WHEN t.invalidated_version > COALESCE(\(TaskOutcomeProjection.version), t.assigned_version) THEN 'cancelled'
                    WHEN c.id IS NOT NULL THEN 'completed'
                    WHEN f.id IS NOT NULL THEN 'failed'
                    WHEN x.id IS NOT NULL THEN 'excused'
                    WHEN \(windows.abandoned) THEN 'cancelled'
                    WHEN \(windows.paused) THEN 'cancelled'
                    WHEN NOT (\(windows.due)) THEN 'upcoming'
                    WHEN t.cutoff_at <= \(bind: windows.asOf) THEN 'missed'
                    WHEN \(bind: windows.ended ? 1 : 0) = 1 THEN 'cancelled'
                    ELSE 'open'
                END AS state,
                CASE WHEN \(completion.late) THEN 1 ELSE 0 END AS late,
                CASE WHEN a.consent_id IS NULL OR \(TaskOutcomeProjection.count) > 1
                    OR \(TaskOutcomeProjection.version) <= t.assigned_version
                    OR t.invalidated_version = \(TaskOutcomeProjection.version)
                    OR (t.invalidated_version IS NOT NULL AND t.invalidated_at IS NULL)
                    OR (t.invalidated_version IS NULL AND (CASE WHEN t.invalidated_at IS NULL THEN 0 ELSE 1 END) <> \(bind: closed ? 1 : 0))
                    OR (c.id IS NOT NULL AND NOT COALESCE((\(completion.valid)), FALSE))
                    THEN 1 ELSE 0 END AS invalid
            FROM task_occurrences t
            LEFT JOIN published_studies p ON p.id = t.publication_id AND p.study_id = \(bind: studyID)
            LEFT JOIN adopted a ON a.publication_id = lower(CAST(p.id AS TEXT)) AND a.revision = p.revision
            \(TaskOutcomeProjection.joins)
            WHERE t.enrollment_id = \(bind: enrollmentID)
        ), versions AS (
            SELECT assigned_version AS version FROM evidence
            UNION ALL SELECT invalidated_version FROM evidence WHERE invalidated_version IS NOT NULL
            UNION ALL SELECT outcome_version FROM evidence WHERE outcome_version <> assigned_version
        )
        SELECT (SELECT COALESCE(MAX(version), 0) FROM versions) AS watermark, MAX(due_at) AS assigned_through,
            (SELECT COUNT(*) - COUNT(DISTINCT version) FROM versions) AS duplicate_versions,
            COUNT(CASE WHEN invalid = 1 THEN 1 END) AS invalid_history,
            COUNT(CASE WHEN is_due = 1 AND state NOT IN ('cancelled', 'excused') THEN 1 END) AS due,
            COUNT(CASE WHEN state = 'completed' THEN 1 END) AS completed,
            COUNT(CASE WHEN state = 'completed' AND is_due = 1 THEN 1 END) AS completed_due,
            COUNT(CASE WHEN state = 'completed' AND late = 1 THEN 1 END) AS completed_late,
            COUNT(CASE WHEN state = 'missed' THEN 1 END) AS missed,
            COUNT(CASE WHEN state = 'open' THEN 1 END) AS open,
            COUNT(CASE WHEN state = 'failed' THEN 1 END) AS failed,
            COUNT(CASE WHEN state = 'excused' THEN 1 END) AS excused,
            COUNT(CASE WHEN state = 'cancelled' THEN 1 END) AS cancelled,
            COUNT(CASE WHEN state = 'upcoming' THEN 1 END) AS upcoming
        FROM evidence
        """
    }

    /// A completion counts only if its receipt matches the assignment, adopted consent and published instrument.
    private func completionEvidence(now: Date) -> (valid: SQLQueryString, late: SQLQueryString) {
        let sqlite = sql.dialect.name == "sqlite"
        let document: SQLQueryString = sqlite ? "c.receipt" : "CAST(c.receipt AS jsonb)"
        func field(_ key: String) -> SQLQueryString {
            sqlite ? "json_extract(\(document), \(bind: "$." + key))" : "(\(document) ->> CAST(\(bind: key) AS TEXT))"
        }
        // Completion receipts use Foundation's default JSONEncoder date representation.
        let referenceOffset = Date.timeIntervalBetween1970AndReferenceDate
        let cutoff: SQLQueryString = sqlite
            ? "round((t.cutoff_at - \(bind: referenceOffset)) * 1000000) / 1000000.0"
            : "CAST(EXTRACT(EPOCH FROM (t.cutoff_at - TIMESTAMPTZ '2001-01-01 00:00:00+00')) AS DOUBLE PRECISION)"
        let accepted: SQLQueryString = sqlite
            ? "CASE WHEN json_type(c.receipt, '$.acceptedAt') IN ('integer', 'real') THEN \(field("acceptedAt")) END"
            : "CASE WHEN jsonb_typeof(\(document) -> 'acceptedAt') = 'number' THEN CAST(\(field("acceptedAt")) AS DOUBLE PRECISION) END"
        let assignmentDigest: SQLQueryString = sqlite ? "json_extract(t.projection, '$.sha256')" : "(CAST(t.projection AS jsonb) ->> 'sha256')"
        let valid: SQLQueryString = """
            lower(\(field("id"))) = lower(CAST(c.id AS TEXT)) AND \(field("taskId")) = t.id
            AND lower(\(field("sessionId"))) = lower(CAST(c.session_id AS TEXT))
            AND lower(\(field("consentId"))) = a.consent_id
            AND CAST(\(field("revision")) AS TEXT) = CAST(a.revision AS TEXT)
            AND \(field("questionnaireSHA256")) = \(assignmentDigest)
            AND \(accepted) <= \(bind: now.timeIntervalSinceReferenceDate)
            """
        // Without a cutoff an occurrence has no deadline, so its completion is never late.
        return (valid, "t.cutoff_at IS NOT NULL AND \(accepted) >= (\(cutoff))")
    }
}
