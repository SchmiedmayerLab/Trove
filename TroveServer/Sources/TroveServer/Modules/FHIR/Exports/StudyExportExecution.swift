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

    /// Keep every locator eligible for another sweep. A PUT may complete after deletion.
    static func cleanup(
        on database: any Database, limit: Int, deletePrefix: (String) async throws -> Void
    ) async throws -> ArtifactCleanupReport {
        guard !database.inTransaction else { throw ArtifactStore.Failure.operationInsideTransaction }
        guard let sql = database as? any SQLDatabase else { throw ArtifactStore.Failure.unsupportedDatabase }
        return try await Self(sql: sql).sweep(limit: limit, deletePrefix: deletePrefix)
    }

    /// Leases change on several connections. Each statement has to read the state that is committed when it starts.
    static func readCommitted(on sql: any SQLDatabase) async throws {
        if sql.dialect.name == "postgresql" {
            try await sql.raw("SET TRANSACTION ISOLATION LEVEL READ COMMITTED").run()
        }
    }

    func enqueue(_ jobID: UUID) async throws {
        try await sql.raw("INSERT INTO study_export_executions (id) VALUES (\(bind: jobID))").run()
    }

    /// Ends an attempt whose lease has expired, and locks the execution until the transaction ends in every case. Returns whether
    /// there was one. The caller counts it in the same transaction, so nothing else may take over an expired attempt.
    func expire(_ jobID: UUID) async throws -> Bool {
        if sql.dialect.name == "sqlite" {
            let updated = try await sql.raw("""
                UPDATE study_export_executions SET attempt_id = NULL, lease_expires_at = NULL
                WHERE id = \(bind: jobID) AND lease_expires_at <= \(Self.sqliteClock)
                  AND NOT EXISTS (SELECT 1 FROM study_export_files WHERE id = \(bind: jobID))
                RETURNING id
                """)
                .first()
            return updated != nil
        }
        let row = try await sql.raw("SELECT public.trove_expire_study_export(\(bind: jobID)) AS expired").first()
        return try row?.decode(column: "expired", as: Bool.self) == true
    }

    /// Starts an attempt if none holds the execution. An expired one has to be ended first.
    func claim(_ jobID: UUID) async throws -> Lease? {
        let statement: SQLQueryString
        if sql.dialect.name == "sqlite" {
            statement = """
                UPDATE study_export_executions
                SET attempt_id = \(bind: UUID()),
                    lease_expires_at = \(Self.sqliteClock) + \(literal: Self.leaseSeconds) / 86400.0
                WHERE id = \(bind: jobID)
                  AND attempt_id IS NULL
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

    /// Whether the attempt still has an unexpired lease. Takes no lock, so the heartbeat can continue.
    func holds(_ lease: Lease) async throws -> Bool {
        let clock = sql.dialect.name == "sqlite" ? Self.sqliteClock : Self.postgresClock
        let execution = try await sql.raw("""
            SELECT 1 FROM study_export_executions
            WHERE id = \(bind: lease.jobID) AND attempt_id = \(bind: lease.attemptID) AND lease_expires_at > \(clock)
            """)
            .first()
        return execution != nil
    }

    /// Relinquishes only the given attempt, including a failed attempt that has already expired. Returns whether it still had the job.
    @discardableResult
    func release(_ lease: Lease) async throws -> Bool {
        if sql.dialect.name == "sqlite" {
            let updated = try await sql.raw("""
                UPDATE study_export_executions
                SET attempt_id = NULL, lease_expires_at = NULL
                WHERE id = \(bind: lease.jobID) AND attempt_id = \(bind: lease.attemptID)
                  AND NOT EXISTS (SELECT 1 FROM study_export_files WHERE id = \(bind: lease.jobID))
                RETURNING id
                """)
                .first()
            return updated != nil
        }
        let row = try await sql.raw("""
            SELECT public.trove_release_study_export(\(bind: lease.jobID), \(bind: lease.attemptID)) AS released
            """)
            .first()
        return try row?.decode(column: "released", as: Bool.self) == true
    }

    func isFree(_ jobID: UUID) async throws -> Bool {
        let execution = try await sql.raw("SELECT 1 FROM study_export_executions WHERE id = \(bind: jobID) AND attempt_id IS NULL").first()
        return execution != nil
    }

    /// Checks that the index of the attempt has no gaps, and closes it. Returns its number of records.
    func sealIndex(_ lease: Lease) async throws -> Int64? {
        let statement: SQLQueryString = sql.dialect.name == "sqlite"
            ? """
                UPDATE study_export_index_builds
                SET record_count = (SELECT count(*) FROM study_export_file_members WHERE job_id = \(bind: lease.jobID))
                WHERE job_id = \(bind: lease.jobID) AND attempt_id = \(bind: lease.attemptID)
                RETURNING record_count
                """
            : "SELECT public.trove_seal_study_export_index(\(bind: lease.jobID), \(bind: lease.attemptID)) AS record_count"
        return try await sql.raw(statement).first()?.decode(column: "record_count", as: Int64.self)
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
                report.deleted += 1
            } catch {
                try Task.checkCancellation()
                report.failed += 1
            }
        }
        return report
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
