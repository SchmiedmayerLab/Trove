// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import FluentSQL
import SQLKit


extension CreateStudyExports {
    // Within each kind, unique positive ordinals fill the range when both count and maximum match.
    private static func captureCountsMatch(schema: String, sqlite: Bool) -> SQLQueryString {
        // PostgreSQL JSON preserves duplicate keys. JSONB would collapse them before this guard can reject them.
        let member: SQLQueryString = sqlite ? "CAST(member AS TEXT)" : "convert_from(member, 'UTF8')::json"
        let jsonType: SQLQueryString = sqlite ? "json_type" : "json_typeof"
        let validJSON: SQLQueryString = sqlite ? "json_valid(\(member))" : "TRUE"
        return """
            SELECT count(*) FILTER (WHERE kind = 'event') = NEW.event_count
                AND coalesce(max(ordinal) FILTER (WHERE kind = 'event'), 0) = NEW.event_count
                AND count(*) FILTER (WHERE kind = 'grant-page') = NEW.grant_page_count
                AND coalesce(max(ordinal) FILTER (WHERE kind = 'grant-page'), 0) = NEW.grant_page_count
                AND count(*) FILTER (WHERE kind = 'task') = NEW.task_count
                AND coalesce(max(ordinal) FILTER (WHERE kind = 'task'), 0) = NEW.task_count
                AND count(*) FILTER (WHERE kind = 'omission-evidence') = NEW.omission_evidence_rows
                AND coalesce(max(ordinal) FILTER (WHERE kind = 'omission-evidence'), 0) = NEW.omission_evidence_rows
                AND count(*) = count(outputs) AND coalesce(sum(outputs), 0) = NEW.output_count
                AND (\(grantPagesMatch(schema: schema, sqlite: sqlite)))
            FROM (
                SELECT kind, ordinal, CASE
                    WHEN kind IN ('omission-evidence', 'grant-page') THEN 0
                    WHEN kind = 'event' AND NOT \(validJSON) THEN NULL
                    WHEN \(jsonType)(\(member)) <> 'object' THEN NULL
                    WHEN kind = 'event' AND
                        (SELECT count(*) FROM json_each(\(member)) WHERE key = 'outputs') = 1 AND
                        \(jsonType)((\(member)) -> 'outputs') = 'array'
                        THEN NULLIF(json_array_length((\(member)) -> 'outputs'), 0)
                    WHEN kind = 'task' AND
                        (SELECT count(*) FROM json_each(\(member)) WHERE key = 'task') = 1 AND
                        \(jsonType)((\(member)) -> 'task') = 'object' THEN CASE
                        WHEN (SELECT count(*) FROM json_each((\(member)) -> 'task') WHERE key = 'completion') > 1 THEN NULL
                        WHEN (\(member)) -> 'task' ->> 'completion' IS NULL THEN 1
                        WHEN \(jsonType)((\(member)) -> 'task' -> 'completion') = 'object' THEN 2
                        END
                    END AS outputs
                FROM \(ident: schema).study_export_capture_members WHERE job_id = NEW.id
            ) counted
            """
    }

    private static func grantDeclarations(schema: String, sqlite: Bool) -> SQLQueryString {
        let member: SQLQueryString = sqlite ? "CAST(member AS TEXT)" : "convert_from(member, 'UTF8')::json"
        let jsonType: SQLQueryString = sqlite ? "json_type" : "json_typeof"
        let valueType: SQLQueryString = sqlite ? "type" : "json_typeof(value)"
        // SQLite's extractors also accept JSON5. The default json_valid mode requires strict JSON.
        let validJSON: SQLQueryString = sqlite ? "json_valid(\(member))" : "TRUE"
        // A missing or null count means inline-only. Check the numeric representation before casting.
        let positiveInteger: SQLQueryString = sqlite
            ? "CASE WHEN type = 'integer' AND typeof(value) = 'integer' AND value > 0 THEN value END"
            : """
            CASE WHEN json_typeof(value) = 'number' AND value::text ~ '^[0-9]{1,19}$' THEN
                CASE WHEN value::text::numeric BETWEEN 1 AND \(literal: Int64.max) THEN value::text::bigint END
            END
            """
        return """
            SELECT ordinal, participant_id, enrollment_id, CASE
                WHEN NOT \(validJSON) THEN NULL
                WHEN \(jsonType)(\(member)) = 'object' THEN (
                    SELECT CASE count(*) WHEN 0 THEN 0 WHEN 1 THEN max(
                        CASE WHEN \(valueType) = 'null' THEN 0 ELSE \(positiveInteger) END
                    ) END
                    FROM json_each(\(member)) WHERE key = 'additionalGrantCount'
                )
            END AS grants
            FROM \(ident: schema).study_export_capture_members WHERE job_id = NEW.id AND kind = 'event'
            """
    }

    private static func grantPagesMatch(schema: String, sqlite: Bool) -> SQLQueryString {
        let member: SQLQueryString = sqlite ? "CAST(member AS TEXT)" : "convert_from(member, 'UTF8')::json"
        let jsonType: SQLQueryString = sqlite ? "json_type" : "json_typeof"
        let validJSON: SQLQueryString = sqlite ? "json_valid(\(member))" : "TRUE"
        let pageSize = StudyExportCaptureStore.grantsPerPage
        // Walk pages backwards, with each event's tail marker first on ties.
        // Each page inherits the size and owner of its run's marker without a range join.
        return """
            WITH declarations AS (
                \(grantDeclarations(schema: schema, sqlite: sqlite))
            ), tails AS (
                SELECT sum(1 + (grants - 1) / \(literal: pageSize)) OVER (ORDER BY ordinal ROWS UNBOUNDED PRECEDING) AS last_ordinal,
                    1 + (grants - 1) % \(literal: pageSize) AS last_size, participant_id, enrollment_id
                FROM declarations WHERE grants > 0
            ), stream AS (
                SELECT last_ordinal AS ordinal, FALSE AS is_page, last_size AS size, participant_id, enrollment_id FROM tails
                UNION ALL
                SELECT ordinal, TRUE, CASE
                    WHEN NOT \(validJSON) THEN NULL
                    WHEN \(jsonType)(\(member)) = 'array' THEN json_array_length(\(member))
                END, participant_id, enrollment_id
                FROM \(ident: schema).study_export_capture_members WHERE job_id = NEW.id AND kind = 'grant-page'
            ), numbered AS (
                SELECT *, count(*) FILTER (WHERE NOT is_page) OVER
                    (ORDER BY ordinal DESC, is_page ROWS UNBOUNDED PRECEDING) AS event_run
                FROM stream
            ), expected AS (
                SELECT *, first_value(ordinal) OVER event_pages AS last_ordinal,
                    first_value(size) OVER event_pages AS last_size,
                    first_value(participant_id) OVER event_pages AS expected_participant,
                    first_value(enrollment_id) OVER event_pages AS expected_enrollment
                FROM numbered
                WINDOW event_pages AS (PARTITION BY event_run ORDER BY ordinal DESC, is_page ROWS UNBOUNDED PRECEDING)
            )
            SELECT NOT EXISTS (SELECT 1 FROM declarations WHERE grants IS NULL)
                AND coalesce((SELECT max(last_ordinal) FROM tails), 0) = NEW.grant_page_count
                AND NOT EXISTS (
                    SELECT 1 FROM expected WHERE is_page AND (
                        event_run = 0 OR size IS NULL OR participant_id <> expected_participant OR enrollment_id <> expected_enrollment
                        OR size <> CASE WHEN ordinal = last_ordinal THEN last_size ELSE \(literal: pageSize) END
                    )
                )
            """
    }

    /// Checks the insert of a job root, which seals its capture build.
    private static func postgresSealChecks() -> SQLQueryString {
        let watermark = CreateCollectionOmissions.latestAdmission(study: "NEW.study_id", schema: "public")
        return """
            PERFORM pg_advisory_xact_lock(hashtextextended('study_export_capture:' || NEW.id::text, 0));
            PERFORM 1 FROM public.study_export_capture_builds WHERE job_id = NEW.id FOR UPDATE;
            IF NOT FOUND THEN
                RAISE EXCEPTION 'Study export job requires its capture build' USING ERRCODE = '23503';
            END IF;
            -- The admission lock orders commits. The watermark query must also see those commits.
            IF current_setting('transaction_isolation') NOT IN ('read committed', 'read uncommitted') THEN
                RAISE EXCEPTION 'Study export sealing requires a fresh admission watermark' USING ERRCODE = '40001';
            END IF;
            -- Take the study FK lock first, in the same order as the capture path.
            PERFORM 1 FROM public.studies WHERE id = NEW.study_id FOR KEY SHARE;
            PERFORM \(CreateCollectionOmissions.admissionOrderLock(study: "NEW.study_id"));
            IF NEW.omission_watermark IS DISTINCT FROM (\(watermark)) THEN
                RAISE EXCEPTION 'Study export omission watermark is stale' USING ERRCODE = '23514';
            END IF;
            IF NOT (\(Self.captureCountsMatch(schema: "public", sqlite: false))) THEN
                RAISE EXCEPTION 'Study export capture members must match the job counts' USING ERRCODE = '23514';
            END IF;
            """
    }

    func createPostgresJobs(on database: any Database) async throws {
        try await database.schema("study_export_jobs")
            .id()
            .field("study_id", .uuid, .required, .references("studies", "id", onDelete: .restrict))
            .field("request_id", .uuid, .required)
            .field("membership", .data, .required)
            .field("event_count", .int64, .required, .sql(unsafeRaw: "DEFAULT 0 CHECK (event_count >= 0)"))
            .field("grant_page_count", .int64, .required, .sql(unsafeRaw: "DEFAULT 0 CHECK (grant_page_count >= 0)"))
            .field("task_count", .int64, .required, .sql(unsafeRaw: "DEFAULT 0 CHECK (task_count >= 0)"))
            .field("omission_watermark", .int64, .required, .sql(unsafeRaw: "DEFAULT 0 CHECK (omission_watermark >= 0)"))
            .field("output_count", .int64, .required, .sql(unsafeRaw: "DEFAULT 0 CHECK (output_count >= 0)"))
            .field("omission_evidence_rows", .int64, .required, .sql(unsafeRaw: "DEFAULT 0 CHECK (omission_evidence_rows >= 0)"))
            .unique(on: "study_id", "request_id")
            .create()
    }

    func createCaptureTables(on sql: any SQLDatabase) async throws {
        let sqlite = sql.dialect.name == "sqlite"
        let uuid: SQLQueryString = sqlite ? "TEXT" : "uuid"
        let ordinal: SQLQueryString = sqlite ? "INTEGER" : "bigint"
        let ordinalCheck: SQLQueryString = sqlite ? "typeof(ordinal) = 'integer' AND ordinal > 0" : "ordinal > 0"
        let revisionCheck: SQLQueryString = sqlite ? "typeof(task_revision) = 'integer' AND task_revision > 0" : "task_revision > 0"
        let bytes: SQLQueryString = sqlite ? "BLOB" : "bytea"
        let tableOptions: SQLQueryString = sqlite ? "WITHOUT ROWID" : ""
        try await sql.raw("""
            CREATE TABLE study_export_capture_builds (
                job_id \(uuid) PRIMARY KEY REFERENCES study_export_jobs(id) DEFERRABLE INITIALLY DEFERRED
            ) \(tableOptions)
            """)
            .run()
        try await sql.raw("""
            CREATE TABLE study_export_capture_members (
                job_id \(uuid) NOT NULL REFERENCES study_export_capture_builds(job_id) NOT DEFERRABLE,
                kind TEXT NOT NULL CHECK (kind IN ('event', 'grant-page', 'task', 'omission-evidence')),
                ordinal \(ordinal) NOT NULL CHECK (\(ordinalCheck)),
                participant_id \(uuid) NOT NULL,
                enrollment_id \(uuid) NOT NULL,
                member \(bytes) NOT NULL,
                task_revision \(ordinal),
                record_id \(uuid),
                CHECK ((kind = 'event') = (record_id IS NOT NULL)),
                CHECK ((kind IN ('event', 'grant-page', 'omission-evidence') AND task_revision IS NULL)
                    OR (kind = 'task' AND task_revision IS NOT NULL AND \(revisionCheck))),
                PRIMARY KEY (job_id, kind, ordinal)
            ) \(tableOptions)
            """)
            .run()
        try await indexCaptureMembers(on: sql)
    }

    private func indexCaptureMembers(on sql: any SQLDatabase) async throws {
        try await sql.raw("""
            CREATE INDEX study_export_capture_members_participant
                ON study_export_capture_members (job_id, participant_id, kind, ordinal)
            """)
            .run()
        try await sql.raw("""
            CREATE INDEX study_export_capture_members_enrollment
                ON study_export_capture_members (job_id, enrollment_id, participant_id)
            """)
            .run()
        try await sql.raw("""
            CREATE INDEX study_export_capture_members_task_revision
                ON study_export_capture_members (job_id, kind, task_revision, ordinal)
                WHERE task_revision IS NOT NULL
            """)
            .run()
        try await sql.raw("""
            CREATE INDEX study_export_capture_members_record
                ON study_export_capture_members (job_id, record_id)
                WHERE record_id IS NOT NULL
            """)
            .run()
    }

    func protectPostgresCapture(on sql: any SQLDatabase) async throws {
        try await createPostgresCaptureGuard(on: sql)
        try await sql.raw("REVOKE ALL ON FUNCTION public.trove_guard_study_export_capture() FROM PUBLIC").run()
        for table in ["study_export_capture_builds", "study_export_capture_members", "study_export_jobs"] {
            try await sql.raw("""
                CREATE TRIGGER \(ident: table + "_capture_guard") BEFORE INSERT OR UPDATE OR DELETE ON \(ident: table)
                FOR EACH ROW EXECUTE FUNCTION public.trove_guard_study_export_capture()
                """)
                .run()
        }
        try await sql.raw("""
            CREATE CONSTRAINT TRIGGER study_export_capture_builds_require_job
            AFTER INSERT ON public.study_export_capture_builds DEFERRABLE INITIALLY DEFERRED
            FOR EACH ROW EXECUTE FUNCTION public.trove_guard_study_export_capture()
            """)
            .run()
    }

    private func createPostgresCaptureGuard(on sql: any SQLDatabase) async throws {
        try await sql.raw("""
            CREATE FUNCTION public.trove_guard_study_export_capture() RETURNS trigger
            LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
            BEGIN
                IF TG_OP <> 'INSERT' THEN
                    RAISE EXCEPTION 'Study export capture is immutable' USING ERRCODE = '23514';
                END IF;

                IF TG_WHEN = 'AFTER' THEN
                    -- A build commits only together with its sealed job.
                    IF NOT EXISTS (SELECT 1 FROM public.study_export_jobs WHERE id = NEW.job_id) THEN
                        RAISE EXCEPTION 'Study export capture requires its job' USING ERRCODE = '23503';
                    END IF;
                ELSIF TG_TABLE_NAME = 'study_export_capture_builds' THEN
                    -- The advisory lock orders a build against the seal of its job.
                    PERFORM pg_advisory_xact_lock(hashtextextended('study_export_capture:' || NEW.job_id::text, 0));
                    IF EXISTS (SELECT 1 FROM public.study_export_jobs WHERE id = NEW.job_id) THEN
                        RAISE EXCEPTION 'Study export capture is sealed' USING ERRCODE = '23514';
                    END IF;
                ELSIF TG_TABLE_NAME = 'study_export_capture_members' THEN
                    PERFORM 1 FROM public.study_export_capture_builds WHERE job_id = NEW.job_id FOR UPDATE;
                    IF NOT FOUND THEN
                        RAISE EXCEPTION 'Study export member requires its capture build' USING ERRCODE = '23503';
                    END IF;
                    IF EXISTS (SELECT 1 FROM public.study_export_jobs WHERE id = NEW.job_id) THEN
                        RAISE EXCEPTION 'Study export capture is sealed' USING ERRCODE = '23514';
                    END IF;
                ELSE
                    \(Self.postgresSealChecks())
                END IF;
                RETURN NEW;
            END;
            $$
            """)
            .run()
    }

    func protectSQLiteCapture(on sql: any SQLDatabase) async throws {
        try await protectSQLiteCaptureMutations(on: sql)
        let watermark = CreateCollectionOmissions.latestAdmission(study: "NEW.study_id", schema: "main")
        try await sql.raw("""
            CREATE TRIGGER study_export_jobs_omission_watermark BEFORE INSERT ON study_export_jobs
            WHEN NEW.omission_watermark <> (\(watermark))
            BEGIN SELECT RAISE(ABORT, 'Study export omission watermark is stale'); END
            """)
            .run()
        try await sql.raw("""
            CREATE TRIGGER study_export_jobs_require_build BEFORE INSERT ON study_export_jobs
            WHEN NOT EXISTS (SELECT 1 FROM study_export_capture_builds WHERE job_id = NEW.id)
            BEGIN SELECT RAISE(ABORT, 'Study export job requires its capture build'); END
            """)
            .run()
        // SQLite can replace a conflicting row without invoking its delete trigger.
        try await sql.raw("""
            CREATE TRIGGER study_export_jobs_no_replace BEFORE INSERT ON study_export_jobs
            WHEN EXISTS (SELECT 1 FROM study_export_jobs WHERE id = NEW.id OR (study_id = NEW.study_id AND request_id = NEW.request_id))
            BEGIN SELECT RAISE(ABORT, 'Study export evidence is immutable'); END
            """)
            .run()
        try await sql.raw("""
            CREATE TRIGGER study_export_jobs_capture_counts BEFORE INSERT ON study_export_jobs
            WHEN NOT (\(Self.captureCountsMatch(schema: "main", sqlite: true)))
            BEGIN SELECT RAISE(ABORT, 'Study export capture members must match the job counts'); END
            """)
            .run()
        try await sql.raw("""
            CREATE TRIGGER study_export_capture_builds_unsealed BEFORE INSERT ON study_export_capture_builds
            WHEN EXISTS (SELECT 1 FROM study_export_jobs WHERE id = NEW.job_id)
                OR EXISTS (SELECT 1 FROM study_export_capture_builds WHERE job_id = NEW.job_id)
            BEGIN SELECT RAISE(ABORT, 'Study export capture builds are immutable'); END
            """)
            .run()
        try await sql.raw("""
            CREATE TRIGGER study_export_capture_members_unsealed BEFORE INSERT ON study_export_capture_members
            WHEN EXISTS (SELECT 1 FROM study_export_jobs WHERE id = NEW.job_id)
                OR EXISTS (
                    SELECT 1 FROM study_export_capture_members
                    WHERE job_id = NEW.job_id AND kind = NEW.kind AND ordinal = NEW.ordinal
                )
                OR NOT EXISTS (SELECT 1 FROM study_export_capture_builds WHERE job_id = NEW.job_id)
            BEGIN SELECT RAISE(ABORT, 'Study export member requires an unsealed capture build and a new ordinal'); END
            """)
            .run()
    }

    private func protectSQLiteCaptureMutations(on sql: any SQLDatabase) async throws {
        for table in ["study_export_capture_builds", "study_export_capture_members"] {
            for action in ["delete", "update"] {
                try await sql.raw("""
                    CREATE TRIGGER \(ident: table + "_no_" + action) BEFORE \(unsafeRaw: action) ON \(ident: table)
                    BEGIN SELECT RAISE(ABORT, 'Study export capture is immutable'); END
                    """)
                    .run()
            }
        }
    }
}
