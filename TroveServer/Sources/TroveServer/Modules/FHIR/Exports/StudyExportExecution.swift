// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit


/// The lease is mutable until an immutable export file exists.
struct StudyExportExecution: Sendable {
    struct Lease: Sendable {
        let jobID: UUID
        let attemptID: UUID
    }

    static let sqliteClock: SQLQueryString = "julianday('now')"
    static let postgresClock: SQLQueryString = "pg_catalog.clock_timestamp()"
    static let leaseSeconds = 300

    let sql: any SQLDatabase

    /// Deletes the objects of abandoned attempts. A PUT may complete after deletion, so the first successful deletion
    /// schedules one final deletion after ``ArtifactStore/finalCleanupDelay``; the final deletion retires the attempt,
    /// and no later sweep claims it. A failed deletion stays claimed and becomes eligible again after an hour.
    static func cleanup(
        on database: any Database, limit: Int, deletePrefix: (String) async throws -> Void
    ) async throws -> ArtifactCleanupReport {
        guard !database.inTransaction else { throw ArtifactStore.Failure.operationInsideTransaction }
        guard let sql = database as? any SQLDatabase else { throw ArtifactStore.Failure.unsupportedDatabase }
        return try await Self(sql: sql).sweep(limit: limit, deletePrefix: deletePrefix)
    }

    func enqueue(_ jobID: UUID) async throws {
        try await sql.raw("INSERT INTO study_export_executions (id) VALUES (\(bind: jobID))").run()
    }

    /// Takes a fresh or expired lease. A competing worker can only take it after expiry or release.
    func claim(_ jobID: UUID) async throws -> Lease? {
        let statement: SQLQueryString
        if sql.dialect.name == "sqlite" {
            statement = """
                UPDATE study_export_executions
                SET attempt_id = \(bind: UUID()),
                    lease_expires_at = \(Self.sqliteClock) + \(literal: Self.leaseSeconds) / 86400.0
                WHERE id = \(bind: jobID)
                  AND (lease_expires_at IS NULL OR lease_expires_at <= \(Self.sqliteClock))
                  AND NOT EXISTS (SELECT 1 FROM study_export_files WHERE id = \(bind: jobID))
                RETURNING attempt_id
                """
        } else {
            statement = "SELECT public.trove_claim_study_export(\(bind: jobID)) AS attempt_id"
        }
        guard let row = try await sql.raw(statement).first(),
              let attempt = try row.decode(column: "attempt_id", as: UUID?.self) else {
            return nil
        }
        return Lease(jobID: jobID, attemptID: attempt)
    }

    func renew(_ lease: Lease) async throws -> Bool {
        if sql.dialect.name == "sqlite" {
            let updated = try await sql.raw("""
                UPDATE study_export_executions
                SET lease_expires_at = \(Self.sqliteClock) + \(literal: Self.leaseSeconds) / 86400.0
                WHERE id = \(bind: lease.jobID) AND attempt_id = \(bind: lease.attemptID)
                  AND lease_expires_at > \(Self.sqliteClock)
                  AND NOT EXISTS (SELECT 1 FROM study_export_files WHERE id = \(bind: lease.jobID))
                RETURNING id
                """)
                .first()
            return updated != nil
        }
        let row = try await sql.raw("""
            SELECT public.trove_renew_study_export(\(bind: lease.jobID), \(bind: lease.attemptID)) AS renewed
            """)
            .first()
        return try row?.decode(column: "renewed", as: Bool.self) == true
    }

    func isPublished(_ lease: Lease) async throws -> Bool {
        let file = try await sql.raw("""
            SELECT id FROM study_export_files WHERE id = \(bind: lease.jobID) AND attempt_id = \(bind: lease.attemptID)
            """)
            .first()
        return file != nil
    }

    /// Relinquishes only the given attempt, including a failed attempt that has already expired.
    func release(_ lease: Lease) async throws {
        if sql.dialect.name == "sqlite" {
            try await sql.raw("""
                UPDATE study_export_executions
                SET attempt_id = NULL, lease_expires_at = NULL
                WHERE id = \(bind: lease.jobID) AND attempt_id = \(bind: lease.attemptID)
                  AND NOT EXISTS (SELECT 1 FROM study_export_files WHERE id = \(bind: lease.jobID))
                """)
                .run()
        } else {
            try await sql.raw("SELECT public.trove_release_study_export(\(bind: lease.jobID), \(bind: lease.attemptID))").run()
        }
    }

    private func sweep(limit: Int, deletePrefix: (String) async throws -> Void) async throws -> ArtifactCleanupReport {
        guard (1...100).contains(limit) else { throw ArtifactStore.Failure.invalidCleanupBatch }
        let clock = sql.dialect.name == "sqlite" ? Self.sqliteClock : Self.postgresClock
        let rows = try await sql.raw("""
            SELECT a.job_id, a.attempt_id FROM study_export_attempts a
            WHERE a.cleanup_after <= \(clock)
                AND NOT EXISTS (
                    SELECT 1 FROM study_export_executions e
                    WHERE e.id = a.job_id AND e.attempt_id = a.attempt_id AND e.lease_expires_at > \(clock)
                )
                AND NOT EXISTS (SELECT 1 FROM study_export_files f WHERE f.id = a.job_id AND f.attempt_id = a.attempt_id)
            ORDER BY a.cleanup_after, a.job_id, a.attempt_id
            LIMIT \(bind: limit)
            """)
            .all()
        var report = ArtifactCleanupReport()
        for row in rows {
            try Task.checkCancellation()
            let attempt = try Lease(
                jobID: row.decode(column: "job_id", as: UUID.self),
                attemptID: row.decode(column: "attempt_id", as: UUID.self)
            )
            guard try await claimCleanup(attempt) else { continue }
            let scope = StudyExportArchiveStorage.Scope(jobID: attempt.jobID, attemptID: attempt.attemptID)
            do {
                try await deletePrefix(scope.prefix + "/")
                try await finishCleanup(attempt)
                report.deleted += 1
            } catch {
                try Task.checkCancellation()
                report.failed += 1
            }
        }
        return report
    }

    /// Schedules the final deletion of a claimed attempt after its first deletion, or retires it after the final one.
    /// Call it only after deleting the attempt's prefix: its condition, a cleanup time within the next hour, also
    /// matches an attempt whose final deletion is due within the hour.
    @discardableResult
    func finishCleanup(_ lease: Lease) async throws -> Bool {
        if sql.dialect.name == "sqlite" {
            let updated = try await sql.raw("""
                UPDATE study_export_attempts
                SET cleanup_after = CASE WHEN last_deleted_at IS NULL
                        THEN \(Self.sqliteClock) + \(literal: Int(ArtifactStore.finalCleanupDelay)) / 86400.0 END,
                    last_deleted_at = coalesce(last_deleted_at, \(Self.sqliteClock))
                WHERE job_id = \(bind: lease.jobID) AND attempt_id = \(bind: lease.attemptID)
                  AND cleanup_after > \(Self.sqliteClock) AND cleanup_after <= \(Self.sqliteClock) + 1.0 / 24.0
                  AND NOT EXISTS (
                      SELECT 1 FROM study_export_files WHERE id = \(bind: lease.jobID) AND attempt_id = \(bind: lease.attemptID)
                  )
                RETURNING job_id
                """)
                .first()
            return updated != nil
        }
        let row = try await sql.raw("""
            SELECT public.trove_finish_study_export_cleanup(\(bind: lease.jobID), \(bind: lease.attemptID)) AS finished
            """)
            .first()
        return try row?.decode(column: "finished", as: Bool.self) == true
    }

    private func claimCleanup(_ lease: Lease) async throws -> Bool {
        if sql.dialect.name == "sqlite" {
            let updated = try await sql.raw("""
                UPDATE study_export_attempts SET cleanup_after = \(Self.sqliteClock) + 1.0 / 24.0
                WHERE job_id = \(bind: lease.jobID) AND attempt_id = \(bind: lease.attemptID) AND cleanup_after <= \(Self.sqliteClock)
                  AND NOT EXISTS (
                      SELECT 1 FROM study_export_executions
                      WHERE id = \(bind: lease.jobID) AND attempt_id = \(bind: lease.attemptID) AND lease_expires_at > \(Self.sqliteClock)
                  )
                  AND NOT EXISTS (
                      SELECT 1 FROM study_export_files WHERE id = \(bind: lease.jobID) AND attempt_id = \(bind: lease.attemptID)
                  )
                RETURNING job_id
                """)
                .first()
            return updated != nil
        }
        let row = try await sql.raw("""
            SELECT public.trove_claim_study_export_cleanup(\(bind: lease.jobID), \(bind: lease.attemptID)) AS claimed
            """)
            .first()
        return try row?.decode(column: "claimed", as: Bool.self) == true
    }
}
