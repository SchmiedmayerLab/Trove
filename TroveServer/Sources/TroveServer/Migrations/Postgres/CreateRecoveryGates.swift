// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import SQLKit


/// No authority is provisioned by migration. All entry points remain private to the installer.
struct CreateRecoveryGates: AsyncMigration {
    func prepare(on database: any Database) async throws {
        try await database.transaction { transaction in
            guard let sql = transaction as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
            if sql.dialect.name == "sqlite" {
                return
            }
            guard sql.dialect.name == "postgresql" else { throw AuditError.unsupportedDatabase }
            let functions = [Self.inactive, Self.environment, Self.gate, Self.candidate, Self.studyOwnership, Self.studyIdentityHistory]
            for statement in Self.tables + functions + Self.studyIdentityGuards {
                try await sql.raw(statement).run()
            }
            try await sql.raw("""
                REVOKE ALL ON public.recovery_environment, public.recovery_scopes,
                    public.recovery_operations, public.recovery_pending, public.recovery_writer_attempts,
                    public.recovery_study_identities FROM PUBLIC
                """)
                .run()
            try await sql.raw("""
                REVOKE ALL ON FUNCTION public.trove_recovery_inactive, public.trove_recovery_environment, public.trove_recovery_gate,
                    public.trove_recovery_candidate, public.trove_recovery_study_ownership, public.trove_recovery_study_identity_history FROM PUBLIC
                """)
                .run()
        }
    }

    func revert(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
        if sql.dialect.name == "sqlite" {
            return
        }
        guard sql.dialect.name == "postgresql" else { throw AuditError.unsupportedDatabase }
        try await database.transaction { transaction in
            guard let connection = transaction as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
            try await connection.raw("LOCK TABLE public.recovery_environment IN ACCESS EXCLUSIVE MODE").run()
            try await connection.raw("LOCK TABLE public.studies, public.recovery_study_identities IN ACCESS EXCLUSIVE MODE").run()
            let authority = try await connection.raw("SELECT singleton FROM public.recovery_environment LIMIT 1").first()
            let retiredStudy = try await connection.raw("""
                SELECT study_id FROM public.recovery_study_identities i
                WHERE NOT EXISTS (SELECT FROM public.studies s WHERE s.id = i.study_id) LIMIT 1
                """)
                .first()
            guard authority == nil, retiredStudy == nil else {
                throw ServerError.conflict("Recovery history requires explicit retirement")
            }
            try await connection.raw("DROP TRIGGER recovery_study_ownership ON public.studies").run()
            try await connection.raw("DROP TRIGGER recovery_study_identity_no_mutation ON public.recovery_study_identities").run()
            try await connection.raw("""
                DROP FUNCTION public.trove_recovery_inactive, public.trove_recovery_candidate,
                    public.trove_recovery_gate, public.trove_recovery_environment,
                    public.trove_recovery_study_ownership, public.trove_recovery_study_identity_history
                """)
                .run()
            try await connection.raw("""
                DROP TABLE public.recovery_pending, public.recovery_operations, public.recovery_scopes,
                    public.recovery_writer_attempts, public.recovery_environment, public.recovery_study_identities
                """)
                .run()
        }
    }
}


extension CreateRecoveryGates {
    private static let studyIdentityGuards: [SQLQueryString] = [
        """
        CREATE TRIGGER recovery_study_ownership AFTER INSERT OR UPDATE ON public.studies
        FOR EACH ROW EXECUTE FUNCTION public.trove_recovery_study_ownership()
        """,
        "ALTER TABLE public.studies ENABLE ALWAYS TRIGGER recovery_study_ownership",
        // Creating the trigger locks the study table against concurrent writers until this backfill commits.
        """
        INSERT INTO public.recovery_study_identities (study_id, team_id)
            SELECT id, group_id FROM public.studies
        """,
        """
        CREATE TRIGGER recovery_study_identity_no_mutation BEFORE UPDATE OR DELETE OR TRUNCATE
        ON public.recovery_study_identities FOR EACH STATEMENT EXECUTE FUNCTION public.trove_recovery_study_identity_history()
        """,
        "ALTER TABLE public.recovery_study_identities ENABLE ALWAYS TRIGGER recovery_study_identity_no_mutation"
    ]

    private static let tables: [SQLQueryString] = [
        """
        CREATE TABLE public.recovery_environment (
            singleton boolean PRIMARY KEY DEFAULT true CHECK (singleton),
            environment_id uuid NOT NULL, generation uuid NOT NULL,
            epoch bigint NOT NULL CHECK (epoch > 0), active boolean NOT NULL DEFAULT false,
            UNIQUE (environment_id, generation)
        )
        """,
        """
        CREATE TABLE public.recovery_writer_attempts (
            singleton boolean PRIMARY KEY DEFAULT true CHECK (singleton)
        )
        """,
        """
        CREATE TABLE public.recovery_scopes (
            scope_kind smallint NOT NULL, scope_id uuid NOT NULL, team_id uuid NOT NULL,
            PRIMARY KEY (scope_kind, scope_id), CHECK (scope_kind BETWEEN 0 AND 2),
            CHECK (scope_kind <> 0 OR team_id = scope_id),
            study_id uuid, participant_id uuid,
            CHECK ((scope_kind = 2) = (study_id IS NOT NULL AND participant_id IS NOT NULL)),
            UNIQUE (study_id, participant_id)
        )
        """,
        """
        CREATE TABLE public.recovery_study_identities (
            study_id uuid PRIMARY KEY, team_id uuid NOT NULL
        )
        """,
        """
        CREATE TABLE public.recovery_operations (
            operation_id uuid PRIMARY KEY, environment_id uuid NOT NULL, generation uuid NOT NULL,
            epoch bigint NOT NULL CHECK (epoch > 0),
            FOREIGN KEY (environment_id, generation) REFERENCES public.recovery_environment (environment_id, generation),
            request bytea NOT NULL CHECK (octet_length(request) BETWEEN 1 AND 4194304), scopes jsonb NOT NULL,
            candidate bigint CHECK (candidate > 0), reservation bytea CHECK (octet_length(reservation) = 32),
            winner bytea CHECK (octet_length(winner) = 32),
            outbox bytea CHECK (octet_length(outbox) BETWEEN 1 AND 4194304), sealed boolean NOT NULL DEFAULT false,
            attempt_id uuid, attempt_quiesced boolean NOT NULL DEFAULT false,
            CHECK ((candidate IS NULL) = (reservation IS NULL)),
            CHECK (winner IS NULL OR reservation IS NOT NULL),
            CHECK (outbox IS NULL OR (winner IS NOT NULL AND winner = reservation)),
            CHECK (NOT sealed OR outbox IS NOT NULL),
            CHECK (attempt_id IS NOT NULL OR NOT attempt_quiesced),
            CHECK (attempt_id IS NULL OR reservation IS NOT NULL)
        )
        """,
        """
        CREATE UNIQUE INDEX recovery_confirmed_slot ON public.recovery_operations (candidate)
            WHERE winner = reservation
        """,
        """
        CREATE TABLE public.recovery_pending (
            operation_id uuid REFERENCES public.recovery_operations, scope_kind smallint, scope_id uuid,
            writing boolean NOT NULL, PRIMARY KEY (operation_id, scope_kind, scope_id),
            FOREIGN KEY (scope_kind, scope_id) REFERENCES public.recovery_scopes
        )
        """,
        "CREATE INDEX recovery_pending_scope ON public.recovery_pending (scope_kind, scope_id, writing)"
    ]

    private static let inactive: SQLQueryString = """
        CREATE FUNCTION public.trove_recovery_inactive()
        RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog AS $$
            SELECT NOT EXISTS (SELECT FROM public.recovery_environment)
                AND NOT EXISTS (SELECT FROM public.recovery_pending)
                AND NOT EXISTS (SELECT FROM public.recovery_operations)
                AND NOT EXISTS (SELECT FROM public.recovery_writer_attempts)
        $$
        """

    private static let environment: SQLQueryString = """
        CREATE FUNCTION public.trove_recovery_environment(
            action text, env uuid, dataset uuid, writer bigint, replacement bigint
        ) RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
        BEGIN
            IF current_setting('transaction_isolation') <> 'read committed' THEN RETURN false; END IF;
            IF action = 'bootstrap' THEN
                INSERT INTO public.recovery_environment (environment_id, generation, epoch)
                    VALUES (env, dataset, writer) ON CONFLICT DO NOTHING;
                IF NOT FOUND THEN RETURN false; END IF;
                INSERT INTO public.recovery_writer_attempts DEFAULT VALUES;
                RETURN true;
            END IF;
            -- Serialize transitions against short dispatch-token transactions. The persistent marker
            -- below also excludes replacement after a connection or process disappears.
            BEGIN
                PERFORM 1 FROM public.recovery_writer_attempts WHERE singleton FOR UPDATE NOWAIT;
                IF NOT FOUND THEN RETURN false; END IF;
            EXCEPTION WHEN lock_not_available THEN
                RETURN false;
            END;
            PERFORM 1 FROM public.recovery_environment
                WHERE environment_id = env AND generation = dataset AND epoch = writer FOR UPDATE;
            IF NOT FOUND OR EXISTS (SELECT FROM public.recovery_operations WHERE NOT sealed OR attempt_id IS NOT NULL) THEN RETURN false; END IF;
            UPDATE public.recovery_environment
                SET active = (action = 'activate'), epoch = CASE WHEN action = 'replace' THEN replacement ELSE writer END
                WHERE (action = 'fence' AND active) OR (action = 'activate' AND NOT active)
                    OR (action = 'replace' AND NOT active AND replacement > writer);
            RETURN FOUND;
        END;
        $$
        """
}


extension CreateRecoveryGates {
    /// Every branch takes the same locks. A second statement after each wait sees committed pending rows.
    static let gate: SQLQueryString = """
        CREATE FUNCTION public.trove_recovery_gate(
            action text, env uuid, dataset uuid, writer bigint, keys jsonb, op uuid, payload bytea, result_bytes bytea
        ) RETURNS text LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
        DECLARE
            k record;
            prior public.recovery_operations%ROWTYPE;
            actual_team uuid;
            missing boolean := false;
        BEGIN
            IF current_setting('transaction_isolation') <> 'read committed' THEN RETURN 'invalid'; END IF;
            PERFORM 1 FROM public.recovery_environment
                WHERE environment_id = env AND generation = dataset AND epoch = writer AND active FOR SHARE;
            IF NOT FOUND THEN RETURN 'inactive'; END IF;
            IF action IS NULL OR keys IS NULL OR jsonb_array_length(keys) = 0 THEN RETURN 'invalid'; END IF;

            FOR k IN
                SELECT *, CASE WHEN enrollment IS NOT NULL THEN 2 WHEN study IS NOT NULL THEN 1 ELSE 0 END AS kind,
                    coalesce(enrollment, study, team) AS id
                FROM jsonb_to_recordset(keys) AS s(team uuid, study uuid, participant uuid, enrollment uuid, writing boolean)
                ORDER BY kind, id
            LOOP
                IF k.team IS NULL OR k.writing IS NULL OR (k.enrollment IS NULL) <> (k.participant IS NULL)
                    OR (k.kind = 2 AND (k.study IS NULL OR NOT EXISTS (
                        SELECT FROM jsonb_to_recordset(keys) AS parent(team uuid, study uuid, enrollment uuid)
                        WHERE parent.team = k.team AND parent.study = k.study AND parent.enrollment IS NULL
                    ))) OR (k.kind > 0 AND NOT EXISTS (
                    SELECT FROM jsonb_to_recordset(keys) AS parent(team uuid, study uuid)
                    WHERE parent.team = k.team AND parent.study IS NULL
                )) THEN RETURN 'invalid'; END IF;
                INSERT INTO public.recovery_scopes VALUES
                    (k.kind, k.id, k.team, CASE WHEN k.kind = 2 THEN k.study END, k.participant) ON CONFLICT DO NOTHING;
                IF k.writing THEN
                    PERFORM 1 FROM public.recovery_scopes
                        WHERE scope_kind = k.kind AND scope_id = k.id AND team_id = k.team
                            AND (k.kind <> 2 OR (study_id = k.study AND participant_id = k.participant)) FOR UPDATE;
                ELSE
                    PERFORM 1 FROM public.recovery_scopes
                        WHERE scope_kind = k.kind AND scope_id = k.id AND team_id = k.team
                            AND (k.kind <> 2 OR (study_id = k.study AND participant_id = k.participant)) FOR SHARE;
                END IF;
                IF NOT FOUND THEN RETURN 'invalid'; END IF;
            END LOOP;

            IF action NOT IN ('effect', 'finish_effect') THEN
                IF op IS NULL OR payload IS NULL OR NOT EXISTS (
                    SELECT FROM jsonb_to_recordset(keys) AS s(writing boolean) WHERE writing
                ) THEN RETURN 'invalid'; END IF;
                -- Never wait on an external reservation attempt under scope locks.
                SELECT * INTO prior FROM public.recovery_operations WHERE operation_id = op FOR UPDATE NOWAIT;
                IF FOUND THEN
                    IF (prior.environment_id, prior.generation, prior.epoch, prior.request, prior.scopes)
                       IS DISTINCT FROM (env, dataset, writer, payload, keys) THEN RETURN 'mismatch'; END IF;
                    IF NOT prior.sealed AND (
                        SELECT count(*) FROM public.recovery_pending p
                        JOIN jsonb_to_recordset(keys) AS s(team uuid, study uuid, participant uuid, enrollment uuid, writing boolean)
                            ON p.scope_kind = CASE WHEN s.enrollment IS NOT NULL THEN 2 WHEN s.study IS NOT NULL THEN 1 ELSE 0 END
                            AND p.scope_id = coalesce(s.enrollment, s.study, s.team)
                            AND p.writing = s.writing
                        WHERE p.operation_id = op
                    ) <> jsonb_array_length(keys) THEN RETURN 'mismatch'; END IF;
                    IF action = 'register' THEN RETURN 'retry'; END IF;
                    IF action = 'seal' AND result_bytes IS NOT NULL AND prior.outbox = result_bytes THEN
                        UPDATE public.recovery_operations SET sealed = true WHERE operation_id = op;
                        DELETE FROM public.recovery_pending WHERE operation_id = op;
                        RETURN 'sealed';
                    END IF;
                    IF action <> 'finish_register' AND (
                        action NOT IN ('claim', 'claim_missing', 'decide', 'decide_missing', 'decide_deleted')
                        OR prior.winner IS NULL OR prior.winner <> prior.reservation OR prior.outbox IS NOT NULL
                        OR prior.attempt_id IS NOT NULL
                    ) THEN RETURN 'invalid'; END IF;
                ELSIF action <> 'register' THEN RETURN 'invalid';
                END IF;
            ELSIF op IS NOT NULL THEN RETURN 'invalid';
            END IF;

            IF EXISTS (
                SELECT FROM jsonb_to_recordset(keys) AS s(team uuid, study uuid, participant uuid, enrollment uuid, writing boolean)
                JOIN public.recovery_pending p ON p.scope_kind = CASE WHEN s.enrollment IS NOT NULL THEN 2 WHEN s.study IS NOT NULL THEN 1 ELSE 0 END
                    AND p.scope_id = coalesce(s.enrollment, s.study, s.team)
                WHERE (p.writing OR s.writing) AND p.operation_id IS DISTINCT FROM op
            ) THEN RETURN 'pending'; END IF;

            -- Study ownership cannot change in place or be recreated. Domain key-share locks are acquired only at
            -- finalization, after the business callback has taken its own domain locks in order.
            FOR k IN SELECT * FROM jsonb_to_recordset(keys) AS s(team uuid, study uuid, participant uuid, enrollment uuid, writing boolean)
                ORDER BY enrollment IS NOT NULL, study IS NOT NULL, coalesce(enrollment, study, team)
            LOOP
                IF k.enrollment IS NOT NULL THEN
                    IF action IN ('finish_effect', 'finish_register', 'decide', 'decide_missing', 'decide_deleted') THEN
                        PERFORM 1 FROM public.enrollments WHERE id = k.enrollment AND study_id = k.study
                            AND participant_id = k.participant FOR SHARE NOWAIT;
                    ELSE
                        PERFORM 1 FROM public.enrollments WHERE id = k.enrollment AND study_id = k.study
                            AND participant_id = k.participant;
                    END IF;
                ELSIF k.study IS NULL THEN
                    IF action IN ('finish_effect', 'finish_register', 'decide', 'decide_missing', 'decide_deleted') THEN
                        PERFORM 1 FROM public.groups WHERE id = k.team FOR KEY SHARE NOWAIT;
                    ELSE
                        PERFORM 1 FROM public.groups WHERE id = k.team;
                    END IF;
                ELSE
                    IF action IN ('finish_effect', 'finish_register', 'decide', 'decide_missing', 'decide_deleted') THEN
                        SELECT group_id INTO actual_team FROM public.studies WHERE id = k.study FOR KEY SHARE NOWAIT;
                    ELSE
                        SELECT group_id INTO actual_team FROM public.studies WHERE id = k.study;
                    END IF;
                    IF FOUND AND actual_team <> k.team THEN RETURN 'invalid'; END IF;
                END IF;
                IF NOT FOUND THEN
                    missing := true;
                    -- A restriction may intentionally delete a scope it holds exclusively.
                    IF action = 'decide_deleted' AND NOT k.writing THEN RETURN 'missing'; END IF;
                END IF;
            END LOOP;
            IF action IN ('claim_missing', 'decide_missing', 'decide_deleted') THEN
                IF NOT missing THEN RETURN 'invalid'; END IF;
            ELSIF missing THEN
                RETURN 'missing';
            END IF;

            IF action = 'register' THEN
                INSERT INTO public.recovery_operations (operation_id, environment_id, generation, epoch, request, scopes)
                    VALUES (op, env, dataset, writer, payload, keys) ON CONFLICT DO NOTHING;
                IF NOT FOUND THEN RETURN 'mismatch'; END IF;
                INSERT INTO public.recovery_pending
                    SELECT op, CASE WHEN enrollment IS NOT NULL THEN 2 WHEN study IS NOT NULL THEN 1 ELSE 0 END,
                        coalesce(enrollment, study, team), writing
                    FROM jsonb_to_recordset(keys) AS s(team uuid, study uuid, participant uuid, enrollment uuid, writing boolean);
            ELSIF action IN ('decide', 'decide_missing', 'decide_deleted') AND result_bytes IS NOT NULL THEN
                UPDATE public.recovery_operations SET outbox = result_bytes WHERE operation_id = op;
            ELSIF action NOT IN ('effect', 'finish_effect', 'finish_register', 'claim', 'claim_missing') THEN RETURN 'invalid';
            END IF;
            RETURN 'ok';
        END;
        $$
        """

    /// Each dispatch owns a committed token. Connection loss cannot release it or admit another epoch.
    static let candidate: SQLQueryString = """
        CREATE FUNCTION public.trove_recovery_candidate(
            action text, env uuid, dataset uuid, writer bigint, keys jsonb, op uuid, payload bytea,
            slot bigint, digest bytea, dispatch uuid, observed bytea
        ) RETURNS text LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
        DECLARE
            prior public.recovery_operations%ROWTYPE;
        BEGIN
            IF current_setting('transaction_isolation') <> 'read committed' THEN RETURN 'invalid'; END IF;
            IF slot IS NULL OR slot < 1 OR digest IS NULL OR octet_length(digest) <> 32 OR dispatch IS NULL THEN
                RETURN 'invalid';
            END IF;
            -- The independent row serializes these short commits with epoch transitions.
            -- Never occupy the bounded attempt pool waiting for another operation or transition.
            PERFORM 1 FROM public.recovery_writer_attempts WHERE singleton FOR SHARE NOWAIT;
            IF NOT FOUND THEN RETURN 'mismatch'; END IF;
            SELECT * INTO prior FROM public.recovery_operations
                WHERE operation_id = op AND environment_id = env AND generation = dataset AND epoch = writer
                    AND request = payload AND scopes = keys FOR UPDATE NOWAIT;
            IF NOT FOUND OR NOT EXISTS (
                SELECT FROM public.recovery_environment
                WHERE environment_id = env AND generation = dataset AND epoch = writer AND active
            ) THEN RETURN 'mismatch'; END IF;
            IF action = 'start' THEN
                IF prior.attempt_id IS NOT NULL AND NOT prior.attempt_quiesced THEN RETURN 'pending'; END IF;
                IF prior.attempt_id IS NULL AND (prior.candidate IS NULL OR (
                    prior.winner <> prior.reservation AND slot - 1 = prior.candidate
                )) THEN
                    UPDATE public.recovery_operations
                        SET candidate = slot, reservation = digest, winner = NULL, attempt_id = dispatch, attempt_quiesced = false
                        WHERE operation_id = op;
                    RETURN 'ok';
                END IF;
                IF slot IS DISTINCT FROM prior.candidate OR digest IS DISTINCT FROM prior.reservation THEN RETURN 'mismatch'; END IF;
                UPDATE public.recovery_operations SET attempt_id = dispatch, attempt_quiesced = false WHERE operation_id = op;
                RETURN 'ok';
            END IF;
            IF slot IS DISTINCT FROM prior.candidate OR digest IS DISTINCT FROM prior.reservation
                OR dispatch IS DISTINCT FROM prior.attempt_id THEN RETURN 'mismatch'; END IF;
            IF action = 'quiesce' THEN
                UPDATE public.recovery_operations SET attempt_quiesced = true WHERE operation_id = op;
                RETURN 'ok';
            END IF;
            IF action = 'finish' AND observed IS NOT NULL AND NOT prior.attempt_quiesced
                AND (prior.winner IS NULL OR prior.winner = observed) THEN
                UPDATE public.recovery_operations SET winner = observed, attempt_id = NULL, attempt_quiesced = false WHERE operation_id = op;
                RETURN 'ok';
            END IF;
            RETURN 'mismatch';
        EXCEPTION WHEN lock_not_available THEN
            RETURN 'pending';
        END;
        $$
        """

    static let studyOwnership: SQLQueryString = """
        CREATE FUNCTION public.trove_recovery_study_ownership() RETURNS trigger
        LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
        BEGIN
            IF TG_OP = 'UPDATE' THEN
                IF NEW.id IS DISTINCT FROM OLD.id OR NEW.group_id IS DISTINCT FROM OLD.group_id THEN
                    RAISE EXCEPTION 'Study identity and team ownership are immutable' USING ERRCODE = '23514';
                END IF;
            ELSE
                -- A previously gated identity remains bound to its original owner after deletion.
                IF EXISTS (SELECT FROM public.recovery_scopes WHERE scope_kind = 1 AND scope_id = NEW.id AND team_id <> NEW.group_id) THEN
                    RAISE EXCEPTION 'Study identity belongs to another team' USING ERRCODE = '23514';
                END IF;
                -- The claim outlives the study. A claimed UUID without a study row is permanently retired.
                INSERT INTO public.recovery_study_identities (study_id, team_id)
                    VALUES (NEW.id, NEW.group_id) ON CONFLICT (study_id) DO NOTHING;
                IF NOT FOUND THEN
                    RAISE EXCEPTION 'Study identity has already been used' USING ERRCODE = '23514';
                END IF;
            END IF;
            RETURN NEW;
        END;
        $$
        """

    static let studyIdentityHistory: SQLQueryString = """
        CREATE FUNCTION public.trove_recovery_study_identity_history() RETURNS trigger
        LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
        BEGIN
            RAISE EXCEPTION 'Study identity history is append-only' USING ERRCODE = '23514';
        END;
        $$
        """
}
