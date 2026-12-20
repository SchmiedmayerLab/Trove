// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit


extension StudyExportBrowserDownloads {
    static func reap(on sql: any SQLDatabase, recovery: RecoveryMembershipMode = .inactive) async throws {
        if case .active(let runtime) = recovery {
            try await reapActive(runtime.gates)
            return
        }
        guard try await RecoveryWithdrawal.inactive(on: sql) else { throw RecoveryGateError.inactive }
        let now = now(on: sql)
        try await sql.raw("""
            DELETE FROM browser_export_transfers WHERE expires_at <= \(now) AND id IN (
                SELECT id FROM browser_export_transfers WHERE expires_at <= \(now) ORDER BY expires_at, id LIMIT 128)
            """)
                .run()
        try await sql.raw("""
            DELETE FROM browser_export_session_fences WHERE expires_at <= \(now) AND session_key IN (
                SELECT s.session_key FROM browser_export_session_fences s
                WHERE s.expires_at <= \(now) AND NOT EXISTS (
                    SELECT 1 FROM browser_export_transfers t WHERE t.session_key = s.session_key)
                ORDER BY s.expires_at, s.session_key LIMIT 128)
            """)
                .run()
    }

    /// Skip pending and locked sessions before the batch limit. Retain the private incarnation
    /// and its retirement evidence when the native expiring grant is removed.
    private static func reapActive(_ gates: RecoveryGateRepository) async throws {
        try await gates.transaction { _, sql in
            guard try await sql.raw("""
                SELECT singleton FROM public.recovery_environment WHERE active AND environment_id = \(bind: gates.writer.environmentID)
                    AND generation = \(bind: gates.writer.datasetGeneration) AND epoch = \(bind: try gates.databaseEpoch) FOR SHARE
                """)
                .all().count == 1 else { throw RecoveryGateError.inactive }
            let eligible: SQLQueryString = """
                r.scope_kind = 11 AND r.scope_id = left(f.session_key, 32)::uuid AND r.scope_namespace = right(f.session_key, 32)::uuid
                    AND NOT EXISTS (SELECT FROM public.recovery_pending p WHERE p.scope_kind = 11
                        AND p.scope_id = r.scope_id AND p.scope_namespace = r.scope_namespace)
                """
            let cutoff = now(on: sql)
            let ids = try await expiredTransfers(eligible: eligible, gates: gates, on: sql)
            try await retire(ids, on: sql)
            try await sql.raw("""
                DELETE FROM public.browser_export_session_fences WHERE session_key IN (
                    SELECT f.session_key FROM public.browser_export_session_fences f JOIN public.recovery_scopes r ON \(eligible)
                    WHERE NOT f.closed AND f.expires_at <= \(cutoff)
                        AND NOT EXISTS (SELECT FROM public.browser_export_transfers t WHERE t.session_key = f.session_key)
                    ORDER BY f.expires_at, f.session_key LIMIT 128 FOR SHARE OF r SKIP LOCKED FOR UPDATE OF f SKIP LOCKED
                )
                """)
                .run()
        }
    }

    private static func expiredTransfers(
        eligible: SQLQueryString, gates: RecoveryGateRepository, on sql: any SQLDatabase
    ) async throws -> [UUID] {
        let cutoff = now(on: sql)
        return try await sql.raw("""
            SELECT t.id FROM public.browser_export_session_fences f
            JOIN public.browser_export_transfers t USING (session_key)
            JOIN public.recovery_browser_transfers b ON b.id = t.id AND b.session_key = t.session_key
                AND b.study_id = t.study_id AND b.export_id = t.export_id AND b.descriptor_digest = sha256(t.descriptor)
            JOIN public.recovery_scopes r ON \(eligible)
            WHERE t.expires_at <= \(cutoff) AND NOT b.retired AND b.delivery_id IS NULL
                AND b.epoch <= \(bind: try gates.databaseEpoch)
                AND NOT EXISTS (
                    SELECT FROM public.recovery_pending p WHERE p.writing AND (
                        (p.scope_kind = 0 AND p.scope_id = b.team_id) OR (p.scope_kind = 1 AND p.scope_id = b.study_id)
                        OR (p.scope_kind = 2 AND EXISTS (
                            SELECT FROM jsonb_to_recordset(b.scopes) d(enrollment uuid) WHERE d.enrollment = p.scope_id
                        )))
                )
            ORDER BY t.expires_at, t.id LIMIT 128 FOR SHARE OF r SKIP LOCKED FOR UPDATE OF f, t, b SKIP LOCKED
            """)
            .all(decodingColumn: "id", as: UUID.self)
    }

    private static func retire(_ ids: [UUID], on sql: any SQLDatabase) async throws {
        if !ids.isEmpty {
            try await sql.raw("""
                WITH retired AS (
                    UPDATE public.recovery_browser_transfers b SET retired = true, retired_from = t.state,
                        retirement_operation_id = (
                            SELECT o.operation_id FROM public.recovery_operations o
                            WHERE o.sealed AND o.scopes -> 0 ? 'browser_session'
                                AND (o.scopes #>> '{0,browser_session,id}')::uuid = left(t.session_key, 32)::uuid
                                AND (o.scopes #>> '{0,browser_session,namespace}')::uuid = right(t.session_key, 32)::uuid
                                AND (convert_from(o.outbox, 'UTF8')::jsonb -> 'outcome') ? 'browserClosed'
                        )
                    FROM public.browser_export_transfers t
                    WHERE b.id = t.id AND b.id IN (\(binds: ids)) AND b.delivery_id IS NULL AND NOT EXISTS (
                        SELECT FROM public.recovery_pending p WHERE p.scope_kind = 11 AND p.scope_id = left(b.session_key, 32)::uuid
                            AND p.scope_namespace = right(b.session_key, 32)::uuid
                    ) RETURNING b.id
                )
                DELETE FROM public.browser_export_transfers t USING retired WHERE t.id = retired.id
                """)
                .run()
        }
    }
}
