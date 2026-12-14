// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import SQLKit


struct CreateStudyExportBrowserDownloads: AsyncMigration {
    private static func protectPostgres(on sql: any SQLDatabase) async throws {
        try await sql.raw("""
            CREATE FUNCTION public.trove_guard_browser_export_expiry() RETURNS trigger
            LANGUAGE plpgsql SET search_path = pg_catalog AS $$
            BEGIN
                IF TG_OP = 'DELETE' THEN
                    IF OLD.expires_at > EXTRACT(EPOCH FROM clock_timestamp()) THEN
                        RAISE EXCEPTION 'Browser export still retained';
                    END IF;
                    RETURN OLD;
                END IF;
                IF (OLD.closed AND NOT NEW.closed) OR NEW.expires_at < OLD.expires_at THEN
                    RAISE EXCEPTION 'Browser export session fence cannot be weakened';
                END IF;
                RETURN NEW;
            END;
            $$
            """)
                .run()
        for table in ["browser_export_session_fences", "browser_export_transfers"] {
            try await sql.raw("""
                CREATE TRIGGER browser_export_retention BEFORE DELETE ON \(ident: table)
                FOR EACH ROW EXECUTE FUNCTION public.trove_guard_browser_export_expiry()
                """)
                    .run()
        }
        try await sql.raw("""
            CREATE TRIGGER browser_export_fence_monotonic BEFORE UPDATE ON browser_export_session_fences
            FOR EACH ROW EXECUTE FUNCTION public.trove_guard_browser_export_expiry()
            """)
                .run()
        try await sql.raw("REVOKE ALL ON FUNCTION public.trove_guard_browser_export_expiry() FROM PUBLIC").run()
    }

    private static func protectSQLite(on sql: any SQLDatabase) async throws {
        for table in ["browser_export_session_fences", "browser_export_transfers"] {
            try await sql.raw("""
                CREATE TRIGGER \(ident: table + "_retention") BEFORE DELETE ON \(ident: table)
                WHEN OLD.expires_at > (julianday('now') - 2440587.5) * 86400
                BEGIN SELECT RAISE(ABORT, 'Browser export still retained'); END
                """)
                    .run()
        }
        try await sql.raw("""
            CREATE TRIGGER browser_export_fence_monotonic BEFORE UPDATE ON browser_export_session_fences
            WHEN (OLD.closed AND NOT NEW.closed) OR NEW.expires_at < OLD.expires_at
            BEGIN SELECT RAISE(ABORT, 'Browser export session fence cannot be weakened'); END
            """)
                .run()
    }

    func prepare(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
        let sqlite = sql.dialect.name == "sqlite"
        let uuid: SQLQueryString = sqlite ? "TEXT" : "UUID"
        let blob: SQLQueryString = sqlite ? "BLOB" : "BYTEA"
        try await sql.raw("""
            CREATE TABLE browser_export_session_fences (
                session_key TEXT PRIMARY KEY NOT NULL CHECK (length(session_key) = 64),
                closed BOOLEAN NOT NULL,
                expires_at DOUBLE PRECISION NOT NULL
            )
            """)
                .run()
        try await sql.raw("""
            CREATE TABLE browser_export_transfers (
                id \(uuid) PRIMARY KEY NOT NULL,
                study_id \(uuid) NOT NULL,
                export_id \(uuid) NOT NULL REFERENCES study_export_jobs(id) ON DELETE RESTRICT,
                session_key TEXT NOT NULL REFERENCES browser_export_session_fences(session_key) ON DELETE RESTRICT,
                issuer TEXT NOT NULL,
                subject TEXT NOT NULL,
                client_id TEXT NOT NULL,
                session_id TEXT NOT NULL,
                token_expires_at DOUBLE PRECISION NOT NULL,
                capability_hash TEXT NOT NULL UNIQUE CHECK (length(capability_hash) = 64),
                descriptor \(blob) NOT NULL,
                state TEXT NOT NULL CHECK (state IN ('awaiting', 'streaming', 'ready', 'released', 'failed', 'cancelled')),
                bytes_sent BIGINT NOT NULL DEFAULT 0 CHECK (bytes_sent >= 0),
                expires_at DOUBLE PRECISION NOT NULL
            )
            """)
                .run()
        try await sql.raw("CREATE INDEX browser_export_session_expiry ON browser_export_session_fences (expires_at)").run()
        try await sql.raw("CREATE INDEX browser_export_transfer_expiry ON browser_export_transfers (expires_at)").run()
        try await sql.raw("CREATE INDEX browser_export_transfer_session ON browser_export_transfers (session_key, expires_at)").run()
        if sqlite {
            try await Self.protectSQLite(on: sql)
        } else {
            try await Self.protectPostgres(on: sql)
        }
    }

    func revert(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
        try await sql.raw("DROP TABLE browser_export_transfers").run()
        try await sql.raw("DROP TABLE browser_export_session_fences").run()
        if sql.dialect.name != "sqlite" {
            try await sql.raw("DROP FUNCTION public.trove_guard_browser_export_expiry()").run()
        }
    }
}
