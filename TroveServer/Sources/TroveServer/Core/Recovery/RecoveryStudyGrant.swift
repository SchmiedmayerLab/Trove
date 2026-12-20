// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit


extension RecoveryStudyGrantRestriction {
    /// Registration uses the same study row as protected draft and data effects. The grant writer already holds the team lock.
    static func lockStudy(_ study: UUID, team: UUID, on transaction: any Database) async throws {
        guard let sql = transaction as? any SQLDatabase, transaction.inTransaction,
              try await sql.raw("""
                  SELECT id FROM public.studies WHERE id = \(bind: study) AND group_id = \(bind: team) FOR UPDATE
                  """)
                  .all().count == 1 else { throw RecoveryGateError.missingTarget }
    }

    static func time(_ grant: UUID, revoked: Bool, on transaction: any Database) async throws -> Int64 {
        let column = revoked ? "revoked_at" : "granted_at"
        guard let sql = transaction as? any SQLDatabase,
              let micros = try await sql.raw("""
                  SELECT (extract(epoch FROM \(ident: column)) * 1000000)::bigint AS micros
                  FROM public.study_grants WHERE id = \(bind: grant) AND \(ident: column) IS NOT NULL
                  """)
                  .first(decodingColumn: "micros", as: Int64.self) else { throw RecoveryGateError.mismatch }
        return micros
    }

    static func verifyAudit(
        _ id: UUID, grant: StudyAccessGrantRecord, revoked: Bool, on transaction: any Database
    ) async throws {
        let issuer = revoked ? "revoked_by_issuer" : "granted_by_issuer"
        let subject = revoked ? "revoked_by_subject" : "granted_by_subject"
        let action: AuditEvent.Action = revoked ? .studyAccessRevoked : .studyAccessGranted
        guard let sql = transaction as? any SQLDatabase,
              try await sql.raw("""
                  SELECT a.id FROM public.audit_events a JOIN public.study_grants g ON g.id = a.target_id
                  WHERE a.id = \(bind: id) AND a.target_id = \(bind: grant.id) AND a.action = \(bind: action.rawValue)
                      AND a.group_id = \(bind: grant.groupID) AND a.study_id = \(bind: grant.studyID)
                      AND a.outcome = 'succeeded' AND a.target_version = \(bind: grant.kind.rawValue)
                      AND a.actor_issuer = g.\(ident: issuer) AND a.actor_subject = g.\(ident: subject)
                  """)
                  .all().count == 1 else { throw RecoveryGateError.mismatch }
    }

    /// Under the ordinary study lock, recheck pending restrictions using a fresh read-committed statement.
    static func requireAvailable(_ study: UUID, on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else { throw RecoveryGateError.unsupportedDatabase }
        guard try await !RecoveryWithdrawal.inactive(on: sql) else {
            return
        }
        if database.inTransaction {
            try await TeamRows.requireReadCommittedRecheck(on: database)
            guard try await sql.raw("SELECT singleton FROM public.recovery_environment WHERE active FOR SHARE NOWAIT").all().count == 1,
                  try await sql.raw("SELECT id FROM public.studies WHERE id = \(bind: study) FOR SHARE").all().count == 1 else {
                throw RecoveryGateError.inactive
            }
        }
        guard try await sql.raw("""
            SELECT 1 FROM public.studies s JOIN public.recovery_environment r ON r.active
            WHERE s.id = \(bind: study) AND NOT EXISTS (
                SELECT 1 FROM public.recovery_pending p WHERE p.writing AND
                    ((p.scope_kind = 0 AND p.scope_id = s.group_id) OR (p.scope_kind = 1 AND p.scope_id = s.id))
            )
            """)
            .all().count == 1 else { throw RecoveryGateError.pending }
    }
}
