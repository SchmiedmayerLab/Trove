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
        /// The attempt of a worker that stopped without recording its failure. Its lease has expired.
        let abandoned: StudyExportExecution.Lease?
    }

    let sql: any SQLDatabase

    private var leaseClock: SQLQueryString {
        sql.dialect.name == "sqlite" ? StudyExportExecution.sqliteClock : StudyExportExecution.postgresClock
    }

    /// A denied preparation waits for its requester instead of repeating itself.
    static func isDenial(_ error: any Error) -> Bool {
        (error as? ServerError)?.status == .forbidden
    }

    /// Records why a preparation did not finish. An attempt that had the lease gives it up in the same transaction and counts as
    /// a failure. Without an attempt, nothing had started, and the next one follows after the shortest wait.
    /// Changes nothing after another worker claimed or published the export, or after the requester retried.
    static func recordFailure(
        _ candidate: Candidate, denied: Bool, on database: any Database, of attempt: StudyExportExecution.Lease? = nil, now: Date = .now
    ) async throws {
        try await database.transaction { transaction in
            guard let sql = transaction as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
            let dispatch = Self(sql: sql)
            let execution = StudyExportExecution(sql: sql)
            // Claims lock dispatch before execution. Renewals and publication lock execution only.
            let isCurrent = try await dispatch.lockEligible(candidate, now: now)
            if let attempt {
                // A late worker no longer has the job, so it cannot count against the attempt that followed.
                guard try await execution.release(attempt), isCurrent else {
                    return
                }
            } else {
                guard isCurrent else {
                    return
                }
                try await execution.lock(candidate.jobID)
            }
            // A new statement sees both the lease and any ready file committed while waiting.
            try await dispatch.updateFailure(candidate, isAttempt: attempt != nil, denied: denied, now: now)
        }
    }

    /// Repeating the request does not replace the requester or interrupt an active attempt.
    func enqueue(_ jobID: UUID, by actor: AuthContext, now: Date = .now) async throws -> Bool {
        let inserted = try await sql.raw("""
            INSERT INTO study_export_dispatch (job_id, requester_issuer, requester_subject, requester_client_id, not_before)
            VALUES (\(bind: jobID), \(bind: actor.issuer), \(bind: actor.subject), \(bind: actor.executingClientID), \(bind: now))
            ON CONFLICT (job_id) DO NOTHING RETURNING job_id
            """)
            .first()
        if inserted != nil {
            return true
        }
        // Only the original requester can retry a blocked preparation of this capture.
        let retried = try await sql.raw("""
            UPDATE study_export_dispatch SET denied = FALSE, not_before = \(bind: now), failures = 0, dispatch_version = dispatch_version + 1
            WHERE job_id = \(bind: jobID) AND denied = TRUE AND requester_issuer = \(bind: actor.issuer)
              AND requester_subject = \(bind: actor.subject)
              AND requester_client_id IS NOT DISTINCT FROM \(bind: actor.executingClientID)
              AND NOT EXISTS (SELECT 1 FROM study_export_files WHERE id = \(bind: jobID))
            RETURNING job_id
            """)
            .first()
        return retried != nil
    }

    func next(now: Date = .now) async throws -> Candidate? {
        guard let row = try await sql.raw("""
            SELECT d.job_id, j.study_id, d.requester_issuer, d.requester_subject, d.requester_client_id, d.dispatch_version, e.attempt_id
            FROM study_export_dispatch d
            JOIN study_export_jobs j ON j.id = d.job_id
            JOIN study_export_executions e ON e.id = d.job_id
            WHERE d.denied = FALSE AND d.not_before <= \(bind: now)
              AND (e.lease_expires_at IS NULL OR e.lease_expires_at <= \(leaseClock))
              AND NOT EXISTS (SELECT 1 FROM study_export_files f WHERE f.id = d.job_id)
            ORDER BY d.not_before, d.job_id LIMIT 1
            """)
            .first() else { return nil }
        let job = try row.decode(column: "job_id", as: UUID.self)
        return try .init(
            jobID: job,
            studyID: row.decode(column: "study_id"),
            requester: .init(issuer: row.decode(column: "requester_issuer"), subject: row.decode(column: "requester_subject")),
            clientID: row.decode(column: "requester_client_id"),
            version: row.decode(column: "dispatch_version"),
            abandoned: row.decode(column: "attempt_id", as: UUID?.self).map { .init(jobID: job, attemptID: $0) }
        )
    }

    /// Serializes claim with changes to the selected dispatch row.
    func lockEligible(_ candidate: Candidate, now: Date = .now) async throws -> Bool {
        let lock: SQLQueryString = sql.dialect.name == "sqlite" ? "" : "FOR UPDATE"
        let row = try await sql.raw("""
            SELECT job_id FROM study_export_dispatch
            WHERE job_id = \(bind: candidate.jobID) AND dispatch_version = \(bind: candidate.version)
              AND denied = FALSE AND not_before <= \(bind: now)
            \(lock)
            """)
            .first()
        return row != nil
    }

    /// Foreground claims share the dispatch lock when a background request already exists. A claim that takes over an abandoned
    /// attempt counts it as a failure and changes the version, so its worker can no longer change the request.
    func lockForForegroundClaim(_ jobID: UUID) async throws {
        if sql.dialect.name != "sqlite" {
            _ = try await sql.raw("SELECT job_id FROM study_export_dispatch WHERE job_id = \(bind: jobID) FOR UPDATE").first()
        }
        try await sql.raw("""
            UPDATE study_export_dispatch SET failures = failures + 1, dispatch_version = dispatch_version + 1
            WHERE job_id = \(bind: jobID)
              AND EXISTS (SELECT 1 FROM study_export_executions WHERE id = \(bind: jobID) AND lease_expires_at <= \(leaseClock))
            """)
            .run()
    }

    private func updateFailure(_ candidate: Candidate, isAttempt: Bool, denied: Bool, now: Date) async throws {
        guard let row = try await sql.raw("SELECT failures FROM study_export_dispatch WHERE job_id = \(bind: candidate.jobID)").first() else {
            throw ServerError.unexpectedError
        }
        let failures = try row.decode(column: "failures", as: Int64.self) + (isAttempt ? 1 : 0)
        // An export that keeps failing reads and locks its participants less and less often.
        let delay = isAttempt ? min(30 * pow(2, Double(min(failures, 6) - 1)), 900) : 30
        try await sql.raw("""
            UPDATE study_export_dispatch SET not_before = \(bind: now.addingTimeInterval(delay)), denied = \(bind: denied),
                failures = \(bind: failures), dispatch_version = dispatch_version + 1
            WHERE job_id = \(bind: candidate.jobID) AND dispatch_version = \(bind: candidate.version) AND denied = FALSE
              AND NOT EXISTS (SELECT 1 FROM study_export_files WHERE id = \(bind: candidate.jobID))
              AND NOT EXISTS (
                SELECT 1 FROM study_export_executions WHERE id = \(bind: candidate.jobID) AND lease_expires_at > \(leaseClock)
              )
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
