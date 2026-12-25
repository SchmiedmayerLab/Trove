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

    let sql: any SQLDatabase

    private var leaseClock: SQLQueryString {
        sql.dialect.name == "sqlite" ? StudyExportExecution.sqliteClock : StudyExportExecution.postgresClock
    }

    /// Do not change dispatch after another worker claims or publishes it, or the requester retries.
    /// A temporary failure keeps the shortest wait.
    static func recordFailure(
        _ candidate: Candidate, denied: Bool, on database: any Database, temporary: Bool = false, now: Date = .now
    ) async throws {
        guard let sql = database as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
        if sql.dialect.name == "sqlite" {
            // SQLite serializes writers before the UPDATE reads the lease.
            try await Self(sql: sql).updateFailure(candidate, denied: denied, temporary: temporary, now: now)
            return
        }
        try await database.transaction { transaction in
            guard let sql = transaction as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
            let dispatch = Self(sql: sql)
            guard try await dispatch.lockEligible(candidate, now: now) else {
                return
            }
            // Claims lock dispatch before execution. Renewals and publication lock execution only.
            try await sql.raw("SELECT public.trove_lock_study_export_execution(\(bind: candidate.jobID))").run()
            // A new statement sees both the lease and any ready file committed while waiting.
            try await dispatch.updateFailure(candidate, denied: denied, temporary: temporary, now: now)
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
            UPDATE study_export_dispatch SET denied = FALSE, not_before = \(bind: now), dispatch_version = dispatch_version + 1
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
            SELECT d.job_id, j.study_id, d.requester_issuer, d.requester_subject, d.requester_client_id, d.dispatch_version
            FROM study_export_dispatch d
            JOIN study_export_jobs j ON j.id = d.job_id
            JOIN study_export_executions e ON e.id = d.job_id
            WHERE d.denied = FALSE AND d.not_before <= \(bind: now)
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

    /// Foreground claims share the dispatch lock when a background request already exists.
    func lockForForegroundClaim(_ jobID: UUID) async throws {
        guard sql.dialect.name != "sqlite" else {
            return
        }
        _ = try await sql.raw("SELECT job_id FROM study_export_dispatch WHERE job_id = \(bind: jobID) FOR UPDATE").first()
    }

    private func updateFailure(_ candidate: Candidate, denied: Bool, temporary: Bool, now: Date) async throws {
        // Every change of the request raises its version. An export that keeps failing locks its participants less and less often.
        let delay = temporary ? 30 : min(30 * pow(2, Double(min(candidate.version, 10) - 1)), 900)
        let next = now.addingTimeInterval(delay)
        try await sql.raw("""
            UPDATE study_export_dispatch SET not_before = \(bind: next), denied = \(bind: denied), dispatch_version = dispatch_version + 1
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
