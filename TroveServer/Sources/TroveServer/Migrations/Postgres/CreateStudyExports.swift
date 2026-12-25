// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import FluentSQL
import SQLKit


struct CreateStudyExports: AsyncMigration {
    func prepare(on database: any Database) async throws {
        try await database.transaction { transaction in
            guard let sql = transaction as? any SQLDatabase else { throw ArtifactStore.Failure.unsupportedDatabase }
            if sql.dialect.name == "sqlite" {
                try await createSQLiteTables(on: sql)
                try await createCaptureTables(on: sql)
                try await protectSQLiteCapture(on: sql)
                try await createDispatch(on: sql)
                try await protectSQLite(on: sql)
                return
            }
            try await createPostgresJobs(on: transaction)
            try await createCaptureTables(on: sql)
            try await protectPostgresCapture(on: sql)
            try await createDispatch(on: sql)
            try await transaction.schema("study_export_executions")
                .field("id", .uuid, .identifier(auto: false), .required, .references("study_export_jobs", "id", onDelete: .restrict))
                .field("attempt_id", .uuid)
                .field(
                    "lease_expires_at",
                    .datetime,
                    .sql(unsafeRaw: "CHECK ((attempt_id IS NULL) = (lease_expires_at IS NULL))")
                )
                .create()
            try await transaction.schema("study_export_files")
                .field("id", .uuid, .identifier(auto: false), .required, .references("study_export_executions", "id", onDelete: .restrict))
                .field("attempt_id", .uuid, .required)
                .field("manifest", .data, .required)
                .field("record_count", .int64, .required, .sql(unsafeRaw: "CHECK (record_count >= 0)"))
                .field("content_descriptor", .data, .required)
                .unique(on: "id", "attempt_id", name: "study_export_files_job_attempt_key")
                .create()
            try await createPostgresFileMembers(on: sql)
            try await createPostgresAttempts(on: sql)
            try await createPostgresAttemptFunctions(on: sql)
            try await createPostgresCleanupFunction(on: sql)
            try await protectPostgresFiles(on: sql)
        }
    }

    func revert(on database: any Database) async throws {
        try await database.transaction { transaction in
            guard let sql = transaction as? any SQLDatabase else { throw ArtifactStore.Failure.unsupportedDatabase }
            if sql.dialect.name != "sqlite" {
                try await sql.raw("LOCK TABLE study_export_jobs IN ACCESS EXCLUSIVE MODE").run()
            }
            guard try await sql.raw("SELECT id FROM study_export_jobs LIMIT 1").all().isEmpty else {
                throw ServerError.conflict("Study export history must be retained")
            }
            try await transaction.schema("study_export_file_members").delete()
            try await transaction.schema("study_export_index_builds").delete()
            try await transaction.schema("study_export_files").delete()
            try await transaction.schema("study_export_attempts").delete()
            try await transaction.schema("study_export_executions").delete()
            try await transaction.schema("study_export_dispatch").delete()
            try await transaction.schema("study_export_capture_members").delete()
            try await transaction.schema("study_export_capture_builds").delete()
            try await transaction.schema("study_export_jobs").delete()
            if sql.dialect.name != "sqlite" {
                try await sql.raw("""
                    DROP FUNCTION public.trove_guard_study_export_file(), public.trove_guard_study_export_file_member(),
                        public.trove_claim_study_export(uuid),
                        public.trove_release_study_export(uuid, uuid), public.trove_renew_study_export(uuid, uuid),
                        public.trove_claim_study_export_cleanup(uuid, uuid), public.trove_expire_study_export(uuid),
                        public.trove_seal_study_export_index(uuid, uuid), public.trove_guard_study_export_capture()
                    """)
                    .run()
            }
        }
    }
    private func createDispatch(on sql: any SQLDatabase) async throws {
        let sqlite = sql.dialect.name == "sqlite"
        let jobType: SQLQueryString = sqlite ? "TEXT" : "uuid"
        let dateType: SQLQueryString = sqlite ? "DATETIME" : "timestamptz"
        let deniedCheck: SQLQueryString = sqlite ? "CHECK (denied IN (0, 1))" : ""
        let versionType: SQLQueryString = sqlite ? "INTEGER" : "bigint"
        let versionCheck: SQLQueryString = sqlite ? "typeof(dispatch_version) = 'integer' AND dispatch_version > 0" : "dispatch_version > 0"
        let failuresCheck: SQLQueryString = sqlite ? "typeof(failures) = 'integer' AND failures >= 0" : "failures >= 0"
        let tableOptions: SQLQueryString = sqlite ? "WITHOUT ROWID" : ""
        try await sql.raw("""
            CREATE TABLE study_export_dispatch (
                job_id \(jobType) PRIMARY KEY REFERENCES study_export_jobs(id) ON DELETE RESTRICT,
                requester_issuer TEXT NOT NULL,
                requester_subject TEXT NOT NULL,
                requester_client_id TEXT,
                not_before \(dateType) NOT NULL,
                denied boolean NOT NULL DEFAULT FALSE \(deniedCheck),
                dispatch_version \(versionType) NOT NULL DEFAULT 1 CHECK (\(versionCheck)),
                failures \(versionType) NOT NULL DEFAULT 0 CHECK (\(failuresCheck))
            ) \(tableOptions)
            """)
            .run()
        try await sql.raw("""
            CREATE INDEX study_export_dispatch_due ON study_export_dispatch (denied, not_before, job_id)
            """)
            .run()
    }

    private func createPostgresAttempts(on sql: any SQLDatabase) async throws {
        try await sql.raw("""
            CREATE TABLE public.study_export_attempts (
                job_id uuid NOT NULL REFERENCES public.study_export_executions(id) ON DELETE RESTRICT,
                attempt_id uuid NOT NULL,
                cleanup_after timestamptz NOT NULL DEFAULT pg_catalog.clock_timestamp(),
                PRIMARY KEY (job_id, attempt_id)
            )
            """)
            .run()
        try await indexAttempts(on: sql)
    }

    private func indexAttempts(on sql: any SQLDatabase) async throws {
        try await sql.raw("""
            CREATE INDEX study_export_attempts_due ON study_export_attempts (cleanup_after, job_id, attempt_id)
            """)
            .run()
    }

    private func createPostgresCleanupFunction(on sql: any SQLDatabase) async throws {
        try await sql.raw("""
            CREATE FUNCTION public.trove_claim_study_export_cleanup(job uuid, attempt uuid) RETURNS boolean
            LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
            BEGIN
                -- Serialize with publication and renewal before checking the ready record.
                PERFORM 1 FROM public.study_export_executions WHERE id = job FOR UPDATE;
                IF NOT FOUND THEN
                    RETURN false;
                END IF;
                UPDATE public.study_export_attempts SET cleanup_after = \(StudyExportExecution.postgresClock) + interval '1 hour'
                WHERE job_id = job AND attempt_id = attempt AND cleanup_after <= \(StudyExportExecution.postgresClock)
                    AND NOT EXISTS (
                        SELECT 1 FROM public.study_export_executions
                        WHERE id = job AND attempt_id = attempt AND lease_expires_at > \(StudyExportExecution.postgresClock)
                    )
                    AND NOT EXISTS (SELECT 1 FROM public.study_export_files WHERE id = job AND attempt_id = attempt);
                -- An expired attempt stays with its execution, so that the next claim still counts it as a failure.
                RETURN FOUND;
            END;
            $$
            """)
            .run()
    }

    private func createPostgresFileMembers(on sql: any SQLDatabase) async throws {
        try await sql.raw("""
            CREATE TABLE public.study_export_index_builds (
                job_id uuid PRIMARY KEY,
                attempt_id uuid NOT NULL,
                record_count bigint,
                CONSTRAINT study_export_index_builds_ready_fk
                    FOREIGN KEY (job_id, attempt_id) REFERENCES public.study_export_files(id, attempt_id)
                        DEFERRABLE INITIALLY DEFERRED
            )
            """)
            .run()
        try await sql.raw("""
            CREATE TABLE public.study_export_file_members (
                job_id uuid NOT NULL REFERENCES public.study_export_index_builds(job_id),
                ordinal bigint NOT NULL CHECK (ordinal > 0),
                member bytea NOT NULL,
                PRIMARY KEY (job_id, ordinal)
            )
            """)
            .run()
        try await sql.raw("""
            CREATE FUNCTION public.trove_guard_study_export_file_member() RETURNS trigger
            LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
            BEGIN
                -- Check both tables in one snapshot. A visible build without a seal can only be ours.
                IF NOT EXISTS (
                    SELECT 1 FROM public.study_export_index_builds b WHERE b.job_id = NEW.job_id AND b.record_count IS NULL
                        AND NOT EXISTS (SELECT 1 FROM public.study_export_files f WHERE f.id = b.job_id)
                ) THEN
                    RAISE EXCEPTION 'Study export members require an unsealed index build' USING ERRCODE = '23514';
                END IF;
                RETURN NEW;
            END;
            $$
            """)
            .run()
        try await sql.raw("""
            CREATE TRIGGER study_export_file_members_unsealed BEFORE INSERT ON public.study_export_file_members
            FOR EACH ROW EXECUTE FUNCTION public.trove_guard_study_export_file_member()
            """)
            .run()
    }
}


extension CreateStudyExports {
    private func protectPostgresFiles(on sql: any SQLDatabase) async throws {
        try await createPostgresReadyGuard(on: sql)
        try await sql.raw("""
            REVOKE ALL ON FUNCTION public.trove_guard_study_export_file(), public.trove_guard_study_export_file_member(),
                public.trove_claim_study_export(uuid),
                public.trove_release_study_export(uuid, uuid), public.trove_renew_study_export(uuid, uuid),
                public.trove_claim_study_export_cleanup(uuid, uuid), public.trove_expire_study_export(uuid),
                public.trove_seal_study_export_index(uuid, uuid) FROM PUBLIC
            """)
            .run()
        try await sql.raw("""
            CREATE TRIGGER study_export_files_current_attempt BEFORE INSERT ON public.study_export_files
            FOR EACH ROW EXECUTE FUNCTION public.trove_guard_study_export_file()
            """)
            .run()
    }

    private func createPostgresReadyGuard(on sql: any SQLDatabase) async throws {
        try await sql.raw("""
            CREATE FUNCTION public.trove_guard_study_export_file() RETURNS trigger
            LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
            BEGIN
                PERFORM 1 FROM public.study_export_executions
                WHERE id = NEW.id AND attempt_id = NEW.attempt_id FOR UPDATE;
                IF NOT FOUND THEN
                    RETURN NULL;
                END IF;

                IF NOT EXISTS (
                    SELECT 1 FROM public.study_export_executions
                    WHERE id = NEW.id AND lease_expires_at > \(StudyExportExecution.postgresClock)
                        AND NOT EXISTS (SELECT 1 FROM public.study_export_files WHERE id = NEW.id)
                ) THEN
                    RETURN NULL;
                END IF;

                IF NOT EXISTS (
                    SELECT 1 FROM public.study_export_index_builds WHERE job_id = NEW.id AND attempt_id = NEW.attempt_id
                ) THEN
                    RAISE EXCEPTION 'Study export file requires its index build' USING ERRCODE = '23503';
                END IF;
                IF NOT EXISTS (
                    SELECT 1 FROM public.study_export_index_builds WHERE job_id = NEW.id AND record_count = NEW.record_count
                ) THEN
                    RAISE EXCEPTION 'Study export record count must match its sealed index' USING ERRCODE = '23514';
                END IF;

                -- Change the row version for older snapshots.
                UPDATE public.study_export_executions SET attempt_id = attempt_id WHERE id = NEW.id;
                RETURN NEW;
            END;
            $$
            """)
            .run()
    }
}

extension CreateStudyExports {
    private func createSQLiteTables(on sql: any SQLDatabase) async throws {
        // Without an implicit rowid, every conflicting key is covered by the insert guards.
        try await sql.raw("""
            CREATE TABLE study_export_jobs (
                id TEXT PRIMARY KEY, study_id TEXT NOT NULL REFERENCES studies(id) ON DELETE RESTRICT,
                request_id TEXT NOT NULL, membership BLOB NOT NULL,
                event_count INTEGER NOT NULL DEFAULT 0 CHECK (typeof(event_count) = 'integer' AND event_count >= 0),
                task_count INTEGER NOT NULL DEFAULT 0 CHECK (typeof(task_count) = 'integer' AND task_count >= 0),
                omission_watermark INTEGER NOT NULL DEFAULT 0 CHECK (typeof(omission_watermark) = 'integer' AND omission_watermark >= 0),
                output_count INTEGER NOT NULL DEFAULT 0 CHECK (typeof(output_count) = 'integer' AND output_count >= 0),
                grant_page_count INTEGER NOT NULL DEFAULT 0 CHECK (typeof(grant_page_count) = 'integer' AND grant_page_count >= 0),
                omission_evidence_rows INTEGER NOT NULL DEFAULT 0 CHECK (typeof(omission_evidence_rows) = 'integer' AND omission_evidence_rows >= 0),
                UNIQUE (study_id, request_id)
            ) WITHOUT ROWID
            """)
            .run()
        try await sql.raw("""
            CREATE TABLE study_export_executions (
                id TEXT PRIMARY KEY REFERENCES study_export_jobs(id) ON DELETE RESTRICT, attempt_id TEXT,
                lease_expires_at REAL CHECK (lease_expires_at IS NULL OR typeof(lease_expires_at) = 'real'),
                CHECK ((attempt_id IS NULL) = (lease_expires_at IS NULL))
            ) WITHOUT ROWID
            """)
            .run()
        try await sql.raw("""
            CREATE TABLE study_export_files (
                id TEXT PRIMARY KEY REFERENCES study_export_executions(id) ON DELETE RESTRICT,
                attempt_id TEXT NOT NULL, manifest BLOB NOT NULL,
                record_count INTEGER NOT NULL CHECK (typeof(record_count) = 'integer' AND record_count >= 0),
                content_descriptor BLOB NOT NULL,
                CONSTRAINT study_export_files_job_attempt_key UNIQUE (id, attempt_id)
            ) WITHOUT ROWID
            """)
            .run()
        try await createSQLiteIndexTables(on: sql)
        try await sql.raw("""
            CREATE TABLE study_export_attempts (
                job_id TEXT NOT NULL REFERENCES study_export_executions(id) ON DELETE RESTRICT,
                attempt_id TEXT NOT NULL, cleanup_after REAL NOT NULL DEFAULT (julianday('now')),
                PRIMARY KEY (job_id, attempt_id)
            ) WITHOUT ROWID
            """)
            .run()
        try await indexAttempts(on: sql)
    }

    private func createSQLiteIndexTables(on sql: any SQLDatabase) async throws {
        try await sql.raw("""
            CREATE TABLE study_export_index_builds (
                job_id TEXT PRIMARY KEY, attempt_id TEXT NOT NULL, record_count INTEGER,
                CONSTRAINT study_export_index_builds_ready_fk
                    FOREIGN KEY (job_id, attempt_id) REFERENCES study_export_files(id, attempt_id)
                        DEFERRABLE INITIALLY DEFERRED
            ) WITHOUT ROWID
            """)
            .run()
        try await sql.raw("""
            CREATE TABLE study_export_file_members (
                job_id TEXT NOT NULL REFERENCES study_export_index_builds(job_id),
                ordinal INTEGER NOT NULL CHECK (typeof(ordinal) = 'integer' AND ordinal > 0),
                member BLOB NOT NULL,
                PRIMARY KEY (job_id, ordinal)
            ) WITHOUT ROWID
            """)
            .run()
    }

    private func protectSQLite(on sql: any SQLDatabase) async throws {
        for table in [
            "study_export_jobs", "study_export_files", "study_export_executions", "study_export_file_members",
            "study_export_index_builds", "study_export_dispatch"
        ] {
            try await sql.raw("""
                CREATE TRIGGER \(ident: table + "_no_delete") BEFORE DELETE ON \(ident: table)
                BEGIN SELECT RAISE(ABORT, 'Study export history is retained'); END
                """)
                .run()
        }
        for table in ["study_export_jobs", "study_export_files", "study_export_file_members"] {
            try await sql.raw("""
                CREATE TRIGGER \(ident: table + "_no_update") BEFORE UPDATE ON \(ident: table)
                BEGIN SELECT RAISE(ABORT, 'Study export evidence is immutable'); END
                """)
                .run()
        }
        // Ignore duplicate enqueues before SQLite can replace the existing requester.
        try await sql.raw("""
            CREATE TRIGGER study_export_dispatch_no_replace BEFORE INSERT ON study_export_dispatch
            WHEN EXISTS (SELECT 1 FROM study_export_dispatch WHERE job_id = NEW.job_id)
            BEGIN SELECT RAISE(IGNORE); END
            """)
            .run()
        try await sql.raw("""
            CREATE TRIGGER study_export_dispatch_no_identity_update
            BEFORE UPDATE OF job_id, requester_issuer, requester_subject, requester_client_id ON study_export_dispatch
            BEGIN SELECT RAISE(ABORT, 'Study export dispatch identity is immutable'); END
            """)
            .run()
        try await sql.raw("""
            CREATE TRIGGER study_export_executions_enqueue BEFORE INSERT ON study_export_executions
            WHEN NEW.attempt_id IS NOT NULL OR NEW.lease_expires_at IS NOT NULL
                OR EXISTS (SELECT 1 FROM study_export_executions WHERE id = NEW.id)
            BEGIN SELECT RAISE(ABORT, 'Study export execution must start without a lease'); END
            """)
            .run()
        try await sql.raw("""
            CREATE TRIGGER study_export_executions_guard_update BEFORE UPDATE ON study_export_executions
            WHEN NEW.id IS NOT OLD.id OR EXISTS (SELECT 1 FROM study_export_files WHERE id = OLD.id)
            BEGIN SELECT RAISE(ABORT, 'Study export execution is immutable'); END
            """)
            .run()
        try await protectSQLiteAttempts(on: sql)
        try await protectSQLiteReadyIndex(on: sql)
    }

    private func protectSQLiteReadyIndex(on sql: any SQLDatabase) async throws {
        try await sql.raw("""
            CREATE TRIGGER study_export_index_builds_no_replace BEFORE INSERT ON study_export_index_builds
            WHEN NEW.record_count IS NOT NULL OR EXISTS (SELECT 1 FROM study_export_index_builds WHERE job_id = NEW.job_id)
            BEGIN SELECT RAISE(ABORT, 'Study export index builds are immutable'); END
            """)
            .run()
        try await sql.raw("""
            CREATE TRIGGER study_export_index_builds_seal BEFORE UPDATE ON study_export_index_builds
            WHEN NEW.job_id IS NOT OLD.job_id OR NEW.attempt_id IS NOT OLD.attempt_id OR OLD.record_count IS NOT NULL OR NOT (
                SELECT count(*) IS NEW.record_count AND coalesce(max(ordinal), 0) IS NEW.record_count
                FROM study_export_file_members WHERE job_id = OLD.job_id
            )
            BEGIN SELECT RAISE(ABORT, 'Study export member ordinals must match the record count'); END
            """)
            .run()
        try await sql.raw("""
            CREATE TRIGGER study_export_file_members_unsealed BEFORE INSERT ON study_export_file_members
            WHEN EXISTS (SELECT 1 FROM study_export_index_builds WHERE job_id = NEW.job_id AND record_count IS NOT NULL)
                OR EXISTS (SELECT 1 FROM study_export_file_members WHERE job_id = NEW.job_id AND ordinal = NEW.ordinal)
            BEGIN SELECT RAISE(ABORT, 'Study export members are immutable'); END
            """)
            .run()
        try await sql.raw("""
            CREATE TRIGGER study_export_files_current_attempt BEFORE INSERT ON study_export_files
            BEGIN
                SELECT RAISE(IGNORE)
                WHERE EXISTS (SELECT 1 FROM study_export_files WHERE id = NEW.id) OR NOT EXISTS (
                    SELECT 1 FROM study_export_executions
                    WHERE id = NEW.id AND attempt_id = NEW.attempt_id AND lease_expires_at > \(StudyExportExecution.sqliteClock)
                );
                SELECT RAISE(ABORT, 'Study export file requires its index build')
                WHERE NOT EXISTS (
                    SELECT 1 FROM study_export_index_builds WHERE job_id = NEW.id AND attempt_id = NEW.attempt_id
                );
                SELECT RAISE(ABORT, 'Study export record count must match its sealed index')
                WHERE NOT EXISTS (
                    SELECT 1 FROM study_export_index_builds WHERE job_id = NEW.id AND record_count = NEW.record_count
                );
            END
            """)
            .run()
    }

    private func protectSQLiteAttempts(on sql: any SQLDatabase) async throws {
        try await sql.raw("""
            CREATE TRIGGER study_export_executions_record_attempt AFTER UPDATE ON study_export_executions
            WHEN NEW.attempt_id IS NOT NULL AND NEW.attempt_id IS NOT OLD.attempt_id
            BEGIN
                INSERT INTO study_export_attempts (job_id, attempt_id) VALUES (NEW.id, NEW.attempt_id);
            END
            """)
            .run()
    }
}
