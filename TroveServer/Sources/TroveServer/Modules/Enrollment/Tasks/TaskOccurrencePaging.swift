//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import SQLKit
import TroveAPITypes


extension TaskOccurrenceStore {
    struct Position {
        let after: Int64
        let upper: Int64?
        let snapshot: Bool
    }

    static let projectionVersion = 1

    var outcomeScope: SQLQueryString {
        "FROM task_occurrences t \(TaskOutcomeProjection.joins) WHERE t.enrollment_id = \(bind: enrollmentID)"
    }

    func position(cursor: UUID?, active: Bool, now: Date) async throws -> Position {
        try await sql.raw(
            """
            DELETE FROM task_sync_cursors WHERE enrollment_id = \(bind: enrollmentID) AND expires_at <= \(bind: now)
            """
        )
            .run()
        guard let cursor else {
            return .init(after: 0, upper: nil, snapshot: true)
        }
        let expired = ServerError(status: .gone, title: "Task cursor expired", detail: "Request a fresh snapshot")
        guard
            let row = try await sql.raw(
                """
                SELECT after_version, upper_version, snapshot, active, enrollment_version FROM task_sync_cursors
                WHERE id = \(bind: cursor) AND enrollment_id = \(bind: enrollmentID) AND participant_id = \(bind: participantID)
                  AND projection_version = \(bind: Self.projectionVersion) AND expires_at > \(bind: now)
                """
            )
                .first()
        else { throw expired }
        let upper = try row.decode(column: "upper_version", as: Int64?.self)
        if upper != nil {
            let originalActive = try row.decode(column: "active", as: Bool.self)
            let originalVersion = try row.decode(column: "enrollment_version", as: Int64.self)
            guard active == originalActive, enrollment.stateVersion == originalVersion else { throw expired }
        }
        return try .init(
            after: row.decode(column: "after_version", as: Int64.self),
            upper: upper,
            snapshot: row.decode(column: "snapshot", as: Bool.self)
        )
    }

    func page(
        _ position: Position,
        watermark: Int64,
        limit: Int,
        active: Bool,
        now: Date
    ) async throws -> Components.Schemas.ParticipantTaskPage {
        // These paths reuse a previously calculated watermark, so check the evidence before applying cursor filters.
        if position.upper != nil || enrollment.taskClosureBase != nil {
            try await TaskOutcomeProjection.requireUnambiguous(in: outcomeScope, on: sql)
        }
        let upper = position.upper ?? watermark
        try await requireUniqueVersions(through: enrollment.taskClosureBase ?? upper)
        let rows: [any SQLRow]
        if let base = enrollment.taskClosureBase {
            rows = position.snapshot ? [] : try await closedRemovals(after: position.after, base: base, limit: limit + 1)
        } else {
            rows = try await changes(position, upper: upper, limit: limit)
        }
        var items = [Item]()
        var invalidated = [String]()
        var after = position.after
        for row in rows.prefix(limit) {
            after = try row.decode(column: "version", as: Int64.self)
            if try enrollment.taskClosureBase != nil || row.decode(column: "invalidated_version", as: Int64?.self) == after {
                invalidated.append(try row.decode(column: "id", as: String.self))
            } else {
                items.append(try TaskOutcomeProjection.item(from: row, at: after))
            }
        }
        let more = rows.count > limit
        let next = Position(after: more ? after : upper, upper: more ? upper : nil, snapshot: more && position.snapshot)
        let reference = try await save(next, active: active, now: now)
        return .init(
            snapshotVersion: upper,
            items: items,
            invalidated: invalidated,
            nextCursor: more ? reference : nil,
            checkpoint: more ? nil : reference
        )
    }

    /// A version-only cursor cannot resume between two changes with the same version.
    /// An exact legacy terminal projection shares the receipt's version. A removal is always a separate change.
    private func requireUniqueVersions(through upper: Int64) async throws {
        let collision = try await sql.raw("""
            SELECT version FROM (
                SELECT assigned_version AS version FROM task_occurrences WHERE enrollment_id = \(bind: enrollmentID)
                UNION ALL
                SELECT invalidated_version FROM task_occurrences WHERE enrollment_id = \(bind: enrollmentID)
                UNION ALL
                SELECT \(TaskOutcomeProjection.version) \(outcomeScope)
                  AND \(TaskOutcomeProjection.version) <> t.assigned_version
            ) changes
            WHERE version <= \(bind: upper)
            GROUP BY version HAVING COUNT(*) > 1
            LIMIT 1
            """)
            .first()
        guard collision == nil else {
            throw ServerError.internalServerError("Task history repeats a change version")
        }
        try await requireLegacyOutcomeAgreement(through: upper)
    }

    private func requireLegacyOutcomeAgreement(through upper: Int64) async throws {
        let batchSize = 100
        var after: Int64 = 0
        // Check ties even when the incoming cursor already covers their version.
        while true {
            let rows = try await sql.raw("""
                SELECT t.assigned_version, t.projection, \(TaskOutcomeProjection.columns) \(outcomeScope)
                  AND t.assigned_version > \(bind: after) AND t.assigned_version <= \(bind: upper)
                  AND \(TaskOutcomeProjection.version) = t.assigned_version
                ORDER BY t.assigned_version LIMIT \(bind: batchSize)
                """)
                .all()
            for row in rows {
                after = try row.decode(column: "assigned_version", as: Int64.self)
                _ = try TaskOutcomeProjection.item(from: row, at: after, coalescingAssignment: true)
            }
            if rows.count < batchSize {
                return
            }
        }
    }

    /// An occurrence has at most three changes: its assignment, a revision removal and a terminal outcome.
    /// Choose its latest change at the fixed upper bound before applying the page position.
    private func visibleChanges(after: Int64, through upper: Int64) -> SQLQueryString {
        """
        WITH candidates AS (
            SELECT t.id, t.projection, t.assigned_version, t.invalidated_version, \(TaskOutcomeProjection.columns)
            FROM task_occurrences t \(TaskOutcomeProjection.joins)
            WHERE t.enrollment_id = \(bind: enrollmentID) AND t.assigned_version <= \(bind: upper)
              AND (t.assigned_version > \(bind: after) OR t.invalidated_version > \(bind: after)
                OR \(TaskOutcomeProjection.version) > \(bind: after))
        ), visible AS (
            SELECT *, CASE
                WHEN invalidated_version <= \(bind: upper)
                  AND (outcome_version IS NULL OR outcome_version > \(bind: upper) OR outcome_version < invalidated_version)
                THEN invalidated_version
                WHEN outcome_version <= \(bind: upper) THEN outcome_version
                ELSE assigned_version
            END AS version
            FROM candidates
        )
        """
    }

    private func changes(_ position: Position, upper: Int64, limit: Int) async throws -> [any SQLRow] {
        let query = visibleChanges(after: position.after, through: upper)
        return try await sql.raw(
            """
            \(query)
            SELECT * FROM visible WHERE version > \(bind: position.after)
              AND (NOT \(bind: position.snapshot) OR invalidated_version IS NULL OR version <> invalidated_version)
            ORDER BY version LIMIT \(bind: limit + 1)
            """
        )
            .all()
    }

    private func closedRemovals(after: Int64, base: Int64, limit: Int) async throws -> [any SQLRow] {
        guard after < base * 2 else {
            return []
        }
        let query = visibleChanges(after: max(0, after - base), through: base)
        // Prior removals retain their versions. Anything still visible receives a removal in the closure range.
        return try await sql.raw(
            """
            \(query), removals AS (
                SELECT id, CASE WHEN version = invalidated_version THEN version ELSE version + \(bind: base) END AS version
                FROM visible
            )
            SELECT id, version FROM removals WHERE version > \(bind: after)
            ORDER BY version LIMIT \(bind: limit)
            """
        )
            .all()
    }

    private func save(_ position: Position, active: Bool, now: Date) async throws -> String {
        let next = UUID()
        let expiry = now.addingTimeInterval(86_400)
        try await sql.raw(
            """
            INSERT INTO task_sync_cursors
                (id, enrollment_id, participant_id, projection_version, enrollment_version, active,
                 after_version, upper_version, snapshot, expires_at)
            VALUES (\(bind: next), \(bind: enrollmentID), \(bind: participantID), \(bind: Self.projectionVersion), \(bind: enrollment.stateVersion),
                \(bind: active), \(bind: position.after), \(bind: position.upper), \(bind: position.snapshot), \(bind: expiry))
            """
        )
            .run()
        return next.uuidString.lowercased()
    }
}
