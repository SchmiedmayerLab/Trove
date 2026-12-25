// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import SQLKit


/// Internal custody for prospectively authorized task derivations.
struct CreateTaskObservationDerivations: AsyncMigration {
    /// Opens the event binding to the PostgreSQL task observation finalization writer.
    var taskObservationFinalization = false

    func prepare(on database: any Database) async throws {
        try await database.transaction { transaction in
            guard let sql = transaction as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
            let postgres = sql.dialect.name == "postgresql"
            try await Self.createTables(postgres: postgres, finalization: taskObservationFinalization, on: sql)
            if postgres {
                try await Self.protectPostgres(finalization: taskObservationFinalization, on: sql)
            } else {
                guard !taskObservationFinalization else { throw AuditError.unsupportedDatabase }
                try await Self.protectSQLite(on: sql)
            }
        }
    }

    func revert(on database: any Database) async throws {
        try await database.transaction { transaction in
            guard let sql = transaction as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
            let postgres = sql.dialect.name == "postgresql"
            if postgres {
                try await sql.raw("LOCK TABLE task_observation_derivations, task_observation_sources IN ACCESS EXCLUSIVE MODE").run()
            }
            let derivation = try await sql.raw("SELECT 1 FROM task_observation_derivations LIMIT 1").first()
            let source = try await sql.raw("SELECT 1 FROM task_observation_sources LIMIT 1").first()
            guard derivation == nil, source == nil else {
                throw ServerError.conflict("Task observation custody must be retained")
            }
            try await sql.raw("DROP TABLE task_observation_derivations").run()
            try await sql.raw("DROP TABLE task_observation_sources").run()
            if postgres {
                try await sql.raw("DROP FUNCTION public.trove_guard_task_observation_derivation()").run()
            }
            if taskObservationFinalization {
                try await sql.raw("DROP FUNCTION public.trove_guard_task_observation_header_binding()").run()
            }
        }
    }
}


extension CreateTaskObservationDerivations {
    private static func createTables(postgres: Bool, finalization: Bool, on sql: any SQLDatabase) async throws {
        let options: SQLQueryString = postgres ? "" : "WITHOUT ROWID"
        // Without finalization, no row can reference a clinical event.
        let closed: SQLQueryString = finalization ? "" : "CONSTRAINT task_observation_finalization_closed CHECK (clinical_event_id IS NULL),"
        try await sql.raw("""
            CREATE TABLE task_observation_sources (
                enrollment_id UUID PRIMARY KEY,
                study_id UUID NOT NULL,
                participant_id UUID NOT NULL,
                source_id UUID NOT NULL UNIQUE,
                kind TEXT NOT NULL DEFAULT 'task-response-worker' CHECK (kind = 'task-response-worker'),
                UNIQUE (source_id, enrollment_id),
                FOREIGN KEY (enrollment_id, study_id, participant_id)
                    REFERENCES enrollments(id, study_id, participant_id) ON DELETE RESTRICT,
                FOREIGN KEY (source_id, participant_id, kind)
                    REFERENCES source_bindings(id, participant_id, kind) ON DELETE RESTRICT
            ) \(options)
            """)
            .run()
        try await sql.raw("""
            CREATE TABLE task_observation_derivations (
                completion_id UUID PRIMARY KEY,
                task_id TEXT NOT NULL,
                enrollment_id UUID NOT NULL,
                source_id UUID,
                clinical_event_id UUID UNIQUE,
                \(closed)
                FOREIGN KEY (completion_id, task_id) REFERENCES task_completions(id, task_id) ON DELETE RESTRICT,
                FOREIGN KEY (task_id, enrollment_id) REFERENCES task_occurrences(id, enrollment_id) ON DELETE RESTRICT,
                FOREIGN KEY (source_id, enrollment_id)
                    REFERENCES task_observation_sources(source_id, enrollment_id) ON DELETE RESTRICT,
                FOREIGN KEY (clinical_event_id, source_id) REFERENCES clinical_events(id, source_id) ON DELETE RESTRICT
            ) \(options)
            """)
            .run()
        try await sql.raw("""
            CREATE INDEX pending_task_observation_derivations ON task_observation_derivations (completion_id)
            WHERE clinical_event_id IS NULL
            """)
            .run()
    }

    // Queue rows can bind their source once. Only the finalization writer binds an event.
    private static func invalidTransition(differs: String) -> String {
        """
        NEW.completion_id \(differs) OLD.completion_id OR NEW.task_id \(differs) OLD.task_id
        OR NEW.enrollment_id \(differs) OLD.enrollment_id OR OLD.source_id IS NOT NULL
        OR NEW.source_id IS NULL OR NEW.clinical_event_id IS NOT NULL
        """
    }

    private static func createPostgresGuard(on sql: any SQLDatabase) async throws {
        try await sql.raw("""
            CREATE FUNCTION public.trove_guard_task_observation_derivation() RETURNS trigger
            LANGUAGE plpgsql SET search_path = pg_catalog AS $$
            BEGIN
                IF TG_OP NOT IN ('INSERT', 'UPDATE') OR (TG_TABLE_NAME = 'task_observation_sources' AND TG_OP <> 'INSERT') THEN
                    RAISE EXCEPTION 'Task observation custody must be retained' USING ERRCODE = '23514';
                END IF;
                PERFORM 1 FROM public.enrollments WHERE id = NEW.enrollment_id AND withdrawn_at IS NULL FOR SHARE;
                IF NOT FOUND THEN
                    RAISE EXCEPTION 'Task observation enrollment is unavailable' USING ERRCODE = '23514';
                END IF;
                IF TG_TABLE_NAME = 'task_observation_sources' THEN
                    PERFORM 1 FROM public.source_bindings WHERE id = NEW.source_id AND revoked_at IS NULL FOR SHARE;
                    IF FOUND THEN RETURN NEW; END IF;
                ELSIF TG_OP = 'INSERT' THEN
                    IF NEW.source_id IS NULL AND NEW.clinical_event_id IS NULL THEN RETURN NEW; END IF;
                ELSIF NOT (\(unsafeRaw: invalidTransition(differs: "IS DISTINCT FROM"))) THEN
                    PERFORM 1 FROM public.task_observation_sources scope
                    JOIN public.source_bindings s ON s.id = scope.source_id
                    WHERE scope.enrollment_id = NEW.enrollment_id AND s.id = NEW.source_id AND s.revoked_at IS NULL
                    FOR SHARE OF s;
                    IF FOUND THEN RETURN NEW; END IF;
                END IF;
                RAISE EXCEPTION 'Invalid task observation custody transition' USING ERRCODE = '23514';
            END;
            $$
            """)
            .run()
        try await sql.raw("REVOKE ALL ON FUNCTION public.trove_guard_task_observation_derivation() FROM PUBLIC").run()
    }

    private static func protectPostgres(finalization: Bool, on sql: any SQLDatabase) async throws {
        try await createPostgresGuard(on: sql)
        let writers: SQLQueryString = finalization ? "WHEN (\(CreateTaskObservationFinalization.otherWriters))" : ""
        try await sql.raw("""
            CREATE TRIGGER task_observation_source_insert BEFORE INSERT ON task_observation_sources
            FOR EACH ROW EXECUTE FUNCTION public.trove_guard_task_observation_derivation()
            """)
            .run()
        try await sql.raw("""
            CREATE TRIGGER task_observation_derivation_transition BEFORE INSERT OR UPDATE ON task_observation_derivations
            FOR EACH ROW \(writers) EXECUTE FUNCTION public.trove_guard_task_observation_derivation()
            """)
            .run()
        try await sql.raw("""
            CREATE TRIGGER task_observation_derivation_no_removal BEFORE DELETE OR TRUNCATE ON task_observation_derivations
            FOR EACH STATEMENT EXECUTE FUNCTION public.trove_guard_task_observation_derivation()
            """)
            .run()
        try await sql.raw("""
            CREATE TRIGGER task_observation_source_no_mutation BEFORE UPDATE OR DELETE OR TRUNCATE ON task_observation_sources
            FOR EACH STATEMENT EXECUTE FUNCTION public.trove_guard_task_observation_derivation()
            """)
            .run()
        for (table, trigger) in [
            ("task_observation_sources", "task_observation_source_insert"),
            ("task_observation_sources", "task_observation_source_no_mutation"),
            ("task_observation_derivations", "task_observation_derivation_transition"),
            ("task_observation_derivations", "task_observation_derivation_no_removal")
        ] {
            try await sql.raw("ALTER TABLE \(ident: table) ENABLE ALWAYS TRIGGER \(ident: trigger)").run()
        }
        if finalization {
            try await guardHeaderBinding(on: sql)
        }
    }

    private static func protectSQLite(on sql: any SQLDatabase) async throws {
        try await sql.raw("""
            CREATE TRIGGER task_observation_derivation_insert BEFORE INSERT ON task_observation_derivations
            WHEN NEW.source_id IS NOT NULL OR NEW.clinical_event_id IS NOT NULL
                OR NOT EXISTS (SELECT 1 FROM enrollments WHERE id = NEW.enrollment_id AND withdrawn_at IS NULL)
                OR EXISTS (SELECT 1 FROM task_observation_derivations WHERE completion_id = NEW.completion_id)
            BEGIN SELECT RAISE(ABORT, 'Invalid task observation custody insert'); END
            """)
            .run()
        try await sql.raw("""
            CREATE TRIGGER task_observation_derivation_transition BEFORE UPDATE ON task_observation_derivations
            WHEN \(unsafeRaw: invalidTransition(differs: "IS NOT")) OR NOT EXISTS (
                SELECT 1 FROM enrollments e JOIN task_observation_sources scope ON scope.enrollment_id = e.id
                JOIN source_bindings s ON s.id = scope.source_id
                WHERE e.id = NEW.enrollment_id AND e.withdrawn_at IS NULL AND s.id = NEW.source_id AND s.revoked_at IS NULL
            )
            BEGIN SELECT RAISE(ABORT, 'Invalid task observation custody transition'); END
            """)
            .run()
        try await sql.raw("""
            CREATE TRIGGER task_observation_source_insert BEFORE INSERT ON task_observation_sources
            WHEN NOT EXISTS (SELECT 1 FROM enrollments WHERE id = NEW.enrollment_id AND withdrawn_at IS NULL)
                OR NOT EXISTS (SELECT 1 FROM source_bindings WHERE id = NEW.source_id AND revoked_at IS NULL)
                OR EXISTS (SELECT 1 FROM task_observation_sources WHERE enrollment_id = NEW.enrollment_id OR source_id = NEW.source_id)
            BEGIN SELECT RAISE(ABORT, 'Task observation source scope is immutable'); END
            """)
            .run()
        try await sql.raw("""
            CREATE TRIGGER task_observation_source_update BEFORE UPDATE ON task_observation_sources
            BEGIN SELECT RAISE(ABORT, 'Task observation source scope is immutable'); END
            """)
            .run()
        for table in ["task_observation_sources", "task_observation_derivations"] {
            try await sql.raw("""
                CREATE TRIGGER \(ident: table + "_no_delete") BEFORE DELETE ON \(ident: table)
                BEGIN SELECT RAISE(ABORT, 'Task observation custody must be retained'); END
                """)
                .run()
        }
    }
}


extension CreateTaskObservationDerivations {
    /// The finalization writer may only bind its pending derivation to the event it inserts.
    private static func guardHeaderBinding(on sql: any SQLDatabase) async throws {
        try await sql.raw(guardBinding).run()
        try await sql.raw("REVOKE ALL ON FUNCTION public.trove_guard_task_observation_header_binding() FROM PUBLIC").run()
        try await sql.raw("""
            CREATE TRIGGER task_observation_header_binding BEFORE INSERT OR UPDATE ON public.task_observation_derivations FOR EACH ROW
            WHEN (\(CreateTaskObservationFinalization.finalizationWriter))
            EXECUTE FUNCTION public.trove_guard_task_observation_header_binding()
            """)
            .run()
        try await sql.raw("ALTER TABLE public.task_observation_derivations ENABLE ALWAYS TRIGGER task_observation_header_binding").run()
    }
}


extension CreateTaskObservationDerivations {
    private static let guardBinding: SQLQueryString = """
        CREATE FUNCTION public.trove_guard_task_observation_header_binding() RETURNS trigger
        LANGUAGE plpgsql SET search_path = pg_catalog AS $$
        BEGIN
            IF TG_OP = 'INSERT' THEN
                RAISE EXCEPTION 'Worker cannot enqueue a receipt' USING ERRCODE = '23514';
            END IF;
            IF session_user = 'trove_task_finalization_worker_draft'
                AND NOT EXISTS (
                    SELECT 1 FROM pg_catalog.pg_auth_members m
                    JOIN pg_catalog.pg_roles r ON r.oid IN (m.member, m.roleid)
                    WHERE r.rolname = current_user
                )
                AND OLD.clinical_event_id IS NULL AND NEW.clinical_event_id IS NOT NULL
                AND OLD.source_id IS NOT NULL AND NEW.source_id IS NOT DISTINCT FROM OLD.source_id
                AND NEW.completion_id IS NOT DISTINCT FROM OLD.completion_id
                AND NEW.task_id IS NOT DISTINCT FROM OLD.task_id
                AND NEW.enrollment_id IS NOT DISTINCT FROM OLD.enrollment_id
            THEN RETURN NEW; END IF;
            RAISE EXCEPTION 'Receipt binding is immutable' USING ERRCODE = '23514';
        END;
        $$
        """
}
