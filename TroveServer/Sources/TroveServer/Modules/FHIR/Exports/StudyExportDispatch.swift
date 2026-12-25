// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit
import TroveAPIServer


/// A preparation request retains its original verified requester, without credentials or cached roles.
struct StudyExportDispatch: Sendable {
    struct Candidate: Sendable {
        let jobID: UUID
        let studyID: UUID
        let requester: AuditActor
        let clientID: String?
        let version: Int64
    }

    enum Claim {
        case started(StudyExportExecution.Lease)
        case refused(String)
    }

    let sql: any SQLDatabase

    private var leaseClock: SQLQueryString {
        sql.dialect.name == "sqlite" ? StudyExportExecution.sqliteClock : StudyExportExecution.postgresClock
    }

    /// The clocks of server processes can differ, so only the database sets and compares the start of the next attempt.
    /// SQLite keeps dates as seconds since 1970.
    var clock: SQLQueryString {
        sql.dialect.name == "sqlite" ? StudyExportBrowserDownloads.now(on: sql) : StudyExportExecution.postgresClock
    }

    /// A denied preparation waits for its requester instead of repeating itself.
    static func isDenial(_ error: any Error) -> Bool {
        (error as? ServerError)?.status == .forbidden
    }

    /// Records that an attempt failed, whether a worker or a researcher's own request started it. It gives up its lease in the same
    /// transaction. Changes nothing if the attempt has ended.
    static func recordFailure(
        of attempt: StudyExportExecution.Lease, denied: Bool, on database: any Database
    ) async throws {
        try await transaction(on: database) { dispatch, execution in
            if try await execution.release(attempt) {
                try await dispatch.fail(attempt.jobID, isAttempt: true, denied: denied)
            }
        }
    }

    /// Records that a worker could not start its attempt, so the next one follows after the shortest wait. An attempt whose worker
    /// stopped counts as a failure instead. Changes nothing if an attempt has the execution or the request changed.
    static func recordFailure(
        toStart candidate: Candidate, denied: Bool, on database: any Database
    ) async throws {
        try await transaction(on: database) { dispatch, execution in
            if try await execution.expire(candidate.jobID) {
                try await dispatch.fail(candidate.jobID, isAttempt: true, denied: false)
            } else if try await execution.isFree(candidate.jobID), try await dispatch.isEligible(candidate) {
                try await dispatch.fail(candidate.jobID, isAttempt: false, denied: denied)
            }
        }
    }

    private static func transaction(
        on database: any Database, _ change: @escaping @Sendable (Self, StudyExportExecution) async throws -> Void
    ) async throws {
        try await database.transaction { transaction in
            guard let sql = transaction as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
            try await StudyExportExecution.readCommitted(on: sql)
            try await change(Self(sql: sql), StudyExportExecution(sql: sql))
        }
    }

    /// Repeating the request does not replace the requester or interrupt an active attempt. The lock of the execution orders the
    /// request with the end of a running attempt, whose failure would otherwise miss a request that has not committed yet.
    func enqueue(_ jobID: UUID, by actor: AuthContext) async throws -> Bool {
        let wasAbandoned = try await StudyExportExecution(sql: sql).expire(jobID)
        let wasQueued = try await insertOrRetry(jobID, by: actor)
        if wasAbandoned {
            try await fail(jobID, isAttempt: true, denied: false)
        }
        return wasQueued
    }

    private func insertOrRetry(_ jobID: UUID, by actor: AuthContext) async throws -> Bool {
        let inserted = try await sql.raw("""
            INSERT INTO study_export_dispatch (job_id, requester_issuer, requester_subject, requester_client_id, not_before)
            VALUES (\(bind: jobID), \(bind: actor.issuer), \(bind: actor.subject), \(bind: actor.executingClientID), \(clock))
            ON CONFLICT (job_id) DO NOTHING RETURNING job_id
            """)
            .first()
        if inserted != nil {
            return true
        }
        // Only the original requester can retry a blocked preparation of this capture.
        let retried = try await sql.raw("""
            UPDATE study_export_dispatch SET denied = FALSE, not_before = \(clock), failures = 0, dispatch_version = dispatch_version + 1
            WHERE job_id = \(bind: jobID) AND denied = TRUE AND requester_issuer = \(bind: actor.issuer)
              AND requester_subject = \(bind: actor.subject)
              AND requester_client_id IS NOT DISTINCT FROM \(bind: actor.executingClientID)
              AND NOT EXISTS (SELECT 1 FROM study_export_files WHERE id = \(bind: jobID))
            RETURNING job_id
            """)
            .first()
        return retried != nil
    }

    func next() async throws -> Candidate? {
        guard let row = try await sql.raw("""
            SELECT d.job_id, j.study_id, d.requester_issuer, d.requester_subject, d.requester_client_id, d.dispatch_version
            FROM study_export_dispatch d
            JOIN study_export_jobs j ON j.id = d.job_id
            JOIN study_export_executions e ON e.id = d.job_id
            WHERE d.denied = FALSE AND d.not_before <= \(clock)
              AND (e.lease_expires_at IS NULL OR e.lease_expires_at <= \(leaseClock))
              AND NOT EXISTS (SELECT 1 FROM study_export_files f WHERE f.id = d.job_id)
            ORDER BY d.not_before, d.job_id LIMIT 1
            """)
            .first() else { return nil }
        return try .init(
            jobID: row.decode(column: "job_id"),
            studyID: row.decode(column: "study_id"),
            requester: .init(issuer: row.decode(column: "requester_issuer"), subject: row.decode(column: "requester_subject")),
            clientID: row.decode(column: "requester_client_id"),
            version: row.decode(column: "dispatch_version")
        )
    }

    /// Starts an attempt, or says why not. Every decision reads the execution under its lock, which this transaction then keeps.
    /// An attempt whose worker stopped counts as a failure, whoever finds it. A researcher's own request then starts the next one
    /// at once, and the worker waits. The transaction has to commit in every case.
    func claim(_ jobID: UUID, for candidate: Candidate?) async throws -> Claim {
        let execution = StudyExportExecution(sql: sql)
        if try await execution.expire(jobID) {
            try await fail(jobID, isAttempt: true, denied: false)
        }
        if let candidate, try await !isEligible(candidate) {
            return .refused("Export preparation request changed")
        }
        guard let lease = try await execution.claim(jobID) else {
            return .refused("Export execution is already active")
        }
        return .started(lease)
    }

    /// Whether the request is still the selected one and due. Failures change it under the lock of the execution.
    private func isEligible(_ candidate: Candidate) async throws -> Bool {
        let row = try await sql.raw("""
            SELECT job_id FROM study_export_dispatch
            WHERE job_id = \(bind: candidate.jobID) AND dispatch_version = \(bind: candidate.version)
              AND denied = FALSE AND not_before <= \(clock)
            """)
            .first()
        return row != nil
    }

    /// The caller holds the lock of the execution. An export that was only prepared within its request has no row here.
    private func fail(_ jobID: UUID, isAttempt: Bool, denied: Bool) async throws {
        guard let row = try await sql.raw("SELECT failures FROM study_export_dispatch WHERE job_id = \(bind: jobID)").first() else {
            return
        }
        let failures = try row.decode(column: "failures", as: Int64.self) + (isAttempt ? 1 : 0)
        // An export that keeps failing reads and locks its participants less and less often.
        let delay = isAttempt ? min(30 * pow(2, Double(min(failures, 6) - 1)), 900) : 30
        let due: SQLQueryString = sql.dialect.name == "sqlite"
            ? "\(clock) + \(bind: delay)"
            : "\(clock) + make_interval(secs => \(bind: delay))"
        try await sql.raw("""
            UPDATE study_export_dispatch SET not_before = \(due), denied = denied OR \(bind: denied),
                failures = \(bind: failures), dispatch_version = dispatch_version + 1
            WHERE job_id = \(bind: jobID)
            """)
            .run()
    }

    func preparation(for job: UUID) async throws -> Components.Schemas.FrozenExportPreparation {
        guard let row = try await sql.raw("""
            SELECT d.job_id AS dispatch_id, COALESCE(d.denied, FALSE) AS denied,
                CASE WHEN e.lease_expires_at > \(leaseClock) THEN 1 ELSE 0 END AS active
            FROM study_export_executions e LEFT JOIN study_export_dispatch d ON d.job_id = e.id
            WHERE e.id = \(bind: job)
            """)
            .first() else { return .awaiting }
        if try row.decode(column: "active", as: Int.self) == 1 {
            return .preparing
        }
        guard try row.decode(column: "dispatch_id", as: UUID?.self) != nil else {
            return .awaiting
        }
        return try row.decode(column: "denied", as: Bool.self) ? .blocked : .queued
    }
}
