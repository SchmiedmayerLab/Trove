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
            let functions = [
                Self.inactive, Self.environment, Self.gate, Self.candidate, Self.studyOwnership, Self.studyIdentityHistory,
                Self.artifactRetirement, Self.sourceRetirementCommit, Self.browserCommit
            ]
            let guards = Self.studyIdentityGuards + Self.artifactRetirementGuards + Self.sourceRetirementGuards + Self.browserGuards
            for statement in Self.tables + Self.browserTables + functions + guards {
                try await sql.raw(statement).run()
            }
            try await sql.raw("""
                REVOKE ALL ON public.recovery_environment, public.recovery_scopes,
                    public.recovery_operations, public.recovery_pending, public.recovery_writer_attempts,
                    public.recovery_study_identities, public.recovery_reservation_winners, public.recovery_browser_transfers FROM PUBLIC
                """)
                .run()
            try await sql.raw("""
                REVOKE ALL ON FUNCTION public.trove_recovery_inactive, public.trove_recovery_environment, public.trove_recovery_gate,
                    public.trove_recovery_candidate, public.trove_recovery_study_ownership, public.trove_recovery_study_identity_history,
                    public.trove_recovery_artifact_retirement, public.trove_recovery_source_retirement_commit,
                    public.trove_recovery_browser_commit FROM PUBLIC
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
            try await connection.raw("DROP TRIGGER browser_session_commit ON public.browser_export_session_fences").run()
            try await connection.raw("DROP TRIGGER browser_transfer_commit ON public.browser_export_transfers").run()
            try await connection.raw("DROP TRIGGER source_bindings_retirement_commit ON public.source_bindings").run()
            try await connection.raw("DROP TRIGGER source_installations_retirement_commit ON public.source_installations").run()
            try await connection.raw("DROP TRIGGER recovery_artifact_retirement ON public.stored_artifacts").run()
            try await connection.raw("DROP TRIGGER recovery_study_ownership ON public.studies").run()
            try await connection.raw("DROP TRIGGER recovery_winner_no_mutation ON public.recovery_reservation_winners").run()
            try await connection.raw("DROP TRIGGER recovery_study_identity_no_mutation ON public.recovery_study_identities").run()
            try await connection.raw("""
                DROP FUNCTION public.trove_recovery_inactive, public.trove_recovery_candidate,
                    public.trove_recovery_gate, public.trove_recovery_environment,
                    public.trove_recovery_study_ownership, public.trove_recovery_study_identity_history,
                    public.trove_recovery_artifact_retirement, public.trove_recovery_source_retirement_commit,
                    public.trove_recovery_browser_commit
                """)
                .run()
            try await connection.raw("""
                DROP TABLE public.recovery_browser_transfers, public.recovery_pending, public.recovery_operations, public.recovery_scopes,
                    public.recovery_writer_attempts, public.recovery_reservation_winners,
                    public.recovery_environment, public.recovery_study_identities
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
        "ALTER TABLE public.recovery_study_identities ENABLE ALWAYS TRIGGER recovery_study_identity_no_mutation",
        """
        CREATE TRIGGER recovery_winner_no_mutation BEFORE UPDATE OR DELETE OR TRUNCATE
        ON public.recovery_reservation_winners FOR EACH STATEMENT EXECUTE FUNCTION public.trove_recovery_study_identity_history()
        """,
        "ALTER TABLE public.recovery_reservation_winners ENABLE ALWAYS TRIGGER recovery_winner_no_mutation"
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
            singleton boolean PRIMARY KEY DEFAULT true CHECK (singleton),
            artifact_scan_after timestamptz, artifact_scan_id uuid,
            CHECK ((artifact_scan_after IS NULL) = (artifact_scan_id IS NULL))
        )
        """,
        """
        CREATE TABLE public.recovery_scopes (
            scope_kind smallint NOT NULL, scope_id uuid NOT NULL, scope_namespace uuid NOT NULL,
            team_id uuid, study_id uuid, participant_id uuid, source_id uuid, provider_registration_id uuid, inference_route_id uuid,
            PRIMARY KEY (scope_kind, scope_id, scope_namespace), CHECK (scope_kind BETWEEN 0 AND 11),
            CHECK (scope_kind = 11 OR scope_namespace = CASE WHEN scope_kind = 5 THEN participant_id ELSE scope_id END),
            CHECK ((scope_kind IN (7, 8)) = (provider_registration_id IS NOT NULL)),
            CHECK ((scope_kind IN (9, 10)) = (inference_route_id IS NOT NULL)),
            CHECK (
                (scope_kind = 11 AND team_id IS NULL AND study_id IS NULL AND participant_id IS NULL AND source_id IS NULL)
                OR (scope_kind = 0 AND team_id IS NOT NULL AND team_id = scope_id
                    AND study_id IS NULL AND participant_id IS NULL AND source_id IS NULL)
                OR (scope_kind = 1 AND team_id IS NOT NULL AND study_id IS NULL AND participant_id IS NULL AND source_id IS NULL)
                OR (scope_kind = 2 AND team_id IS NOT NULL AND study_id IS NOT NULL AND participant_id IS NOT NULL AND source_id IS NULL)
                OR (scope_kind = 3 AND team_id IS NULL AND study_id IS NULL AND participant_id IS NOT NULL
                    AND participant_id = scope_id AND source_id IS NULL)
                OR (scope_kind = 4 AND team_id IS NULL AND study_id IS NULL AND participant_id IS NOT NULL AND source_id IS NULL)
                OR (scope_kind = 5 AND team_id IS NULL AND study_id IS NULL AND participant_id IS NOT NULL AND source_id IS NOT NULL)
                OR (scope_kind = 6 AND (
                    (team_id IS NOT NULL AND study_id IS NOT NULL AND participant_id IS NULL AND source_id IS NULL)
                    OR (team_id IS NULL AND study_id IS NULL AND participant_id IS NOT NULL AND source_id IS NOT NULL)
                ))
                OR (scope_kind = 7 AND team_id IS NULL AND study_id IS NULL AND participant_id IS NULL AND source_id IS NULL
                    AND provider_registration_id = scope_id)
                OR (scope_kind = 8 AND team_id IS NULL AND study_id IS NULL AND participant_id IS NOT NULL AND source_id IS NOT NULL)
                OR (scope_kind = 9 AND team_id IS NULL AND study_id IS NULL AND participant_id IS NULL AND source_id IS NULL
                    AND inference_route_id = scope_id)
                OR (scope_kind = 10 AND team_id IS NOT NULL AND study_id IS NULL AND participant_id IS NULL AND source_id IS NULL)
            ),
            UNIQUE (study_id, participant_id)
        )
        """,
        """
        CREATE TABLE public.recovery_study_identities (
            study_id uuid PRIMARY KEY, team_id uuid NOT NULL
        )
        """,
        """
        CREATE TABLE public.recovery_reservation_winners (
            environment_id uuid NOT NULL, generation uuid NOT NULL,
            sequence bigint NOT NULL CHECK (sequence > 0), digest bytea NOT NULL CHECK (octet_length(digest) = 32),
            PRIMARY KEY (environment_id, generation, sequence),
            FOREIGN KEY (environment_id, generation) REFERENCES public.recovery_environment (environment_id, generation)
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
            retired_artifact_id uuid UNIQUE CHECK (retired_artifact_id IS NULL OR (winner IS NOT NULL AND winner = reservation)),
            cleanup_dispatch_id uuid UNIQUE, cleanup_dispatch_epoch bigint,
            cleanup_dispatch_claim bytea CHECK (octet_length(cleanup_dispatch_claim) BETWEEN 1 AND 8192),
            CHECK ((cleanup_dispatch_id IS NULL) = (cleanup_dispatch_epoch IS NULL)),
            CHECK ((cleanup_dispatch_id IS NULL) = (cleanup_dispatch_claim IS NULL)),
            CHECK (cleanup_dispatch_id IS NULL OR (sealed AND retired_artifact_id IS NOT NULL AND cleanup_dispatch_epoch > 0)),
            CHECK ((candidate IS NULL) = (reservation IS NULL)),
            CHECK (winner IS NULL OR reservation IS NOT NULL),
            CHECK (outbox IS NULL OR (winner IS NOT NULL AND winner = reservation)),
            CHECK (NOT sealed OR outbox IS NOT NULL),
            CHECK (attempt_id IS NOT NULL OR NOT attempt_quiesced),
            CHECK (attempt_id IS NULL OR reservation IS NOT NULL)
        )
        """,
        """
        CREATE INDEX recovery_candidate_slot ON public.recovery_operations (candidate) WHERE candidate IS NOT NULL
        """,
        """
        CREATE UNIQUE INDEX recovery_confirmed_slot ON public.recovery_operations (candidate)
            WHERE winner = reservation
        """,
        """
        CREATE TABLE public.recovery_pending (
            operation_id uuid REFERENCES public.recovery_operations, scope_kind smallint, scope_id uuid,
            scope_namespace uuid, writing boolean NOT NULL, PRIMARY KEY (operation_id, scope_kind, scope_id, scope_namespace),
            FOREIGN KEY (scope_kind, scope_id, scope_namespace) REFERENCES public.recovery_scopes
        )
        """,
        "CREATE INDEX recovery_browser_decisions ON public.recovery_operations (scopes) WHERE scopes -> 0 ? 'browser_session' AND outbox IS NOT NULL",
        "CREATE INDEX recovery_pending_scope ON public.recovery_pending (scope_kind, scope_id, scope_namespace, writing)"
    ]

    private static let inactive: SQLQueryString = """
        CREATE FUNCTION public.trove_recovery_inactive()
        RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog AS $$
            SELECT NOT EXISTS (SELECT FROM public.recovery_environment)
                AND NOT EXISTS (SELECT FROM public.recovery_pending)
                AND NOT EXISTS (SELECT FROM public.recovery_operations)
                AND NOT EXISTS (SELECT FROM public.recovery_reservation_winners)
                AND NOT EXISTS (SELECT FROM public.recovery_writer_attempts)
                AND NOT EXISTS (SELECT FROM public.recovery_browser_transfers)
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
            IF NOT FOUND OR EXISTS (SELECT FROM public.recovery_browser_transfers WHERE delivery_id IS NOT NULL) OR EXISTS (
                SELECT FROM public.recovery_operations WHERE NOT sealed OR attempt_id IS NOT NULL OR cleanup_dispatch_id IS NOT NULL
            ) THEN RETURN false; END IF;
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
    /// Each dispatch owns a committed token. Connection loss cannot release it or admit another epoch.
    static let candidate: SQLQueryString = """
        CREATE FUNCTION public.trove_recovery_candidate(
            action text, env uuid, dataset uuid, writer bigint, keys jsonb, op uuid, payload bytea,
            slot bigint, digest bytea, dispatch uuid, observed bytea
        ) RETURNS text LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
        DECLARE
            prior public.recovery_operations%ROWTYPE;
            known bytea;
            predecessor bytea;
            in_flight boolean;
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
                -- Serialize admission only for this slot. A different operation must not retain permission
                -- to create the same key while its first writer confirms. The token outlives this short lock.
                IF NOT pg_try_advisory_xact_lock(hashtextextended('recovery-candidate:' || slot::text, 0)) THEN
                    RETURN 'pending';
                END IF;
                -- The previous winner survives even after every losing candidate has moved on.
                -- Observe the token and the committed winner in the same statement snapshot.
                SELECT (SELECT w.digest FROM public.recovery_reservation_winners w
                    WHERE w.environment_id = env AND w.generation = dataset AND w.sequence = slot),
                    EXISTS (SELECT FROM public.recovery_operations WHERE candidate = slot AND operation_id <> op
                        AND attempt_id IS NOT NULL AND NOT attempt_quiesced)
                    INTO known, in_flight;
                IF known IS NULL AND in_flight THEN RETURN 'pending'; END IF;
                IF prior.candidate IS NOT NULL AND prior.candidate <> slot AND NOT (
                    prior.attempt_id IS NULL AND prior.winner IS NOT NULL AND prior.winner <> prior.reservation
                    AND slot - 1 = prior.candidate
                ) THEN RETURN 'mismatch'; END IF;
                IF EXISTS (SELECT FROM public.recovery_operations WHERE candidate = slot AND winner IS NOT NULL
                    AND winner IS DISTINCT FROM known) THEN RETURN 'mismatch'; END IF;
                IF slot > 1 THEN
                    SELECT w.digest INTO predecessor FROM public.recovery_reservation_winners w
                        WHERE w.environment_id = env AND w.generation = dataset AND w.sequence = slot - 1;
                    IF predecessor IS NULL OR observed IS NULL THEN RETURN 'missing'; END IF;
                    IF predecessor <> observed THEN RETURN 'conflict'; END IF;
                END IF;
                IF prior.attempt_id IS NULL AND (prior.candidate IS NULL OR (
                    prior.winner <> prior.reservation AND slot - 1 = prior.candidate AND prior.winner = predecessor
                )) THEN
                    UPDATE public.recovery_operations
                        SET candidate = slot, reservation = digest, winner = NULL, attempt_id = dispatch, attempt_quiesced = false
                        WHERE operation_id = op;
                ELSE
                    IF slot IS DISTINCT FROM prior.candidate OR digest IS DISTINCT FROM prior.reservation THEN RETURN 'mismatch'; END IF;
                    UPDATE public.recovery_operations SET attempt_id = dispatch, attempt_quiesced = false WHERE operation_id = op;
                END IF;
                RETURN CASE WHEN known IS NULL THEN 'create' ELSE 'verify:' || encode(known, 'base64') END;
            END IF;
            IF slot IS DISTINCT FROM prior.candidate OR digest IS DISTINCT FROM prior.reservation
                OR dispatch IS DISTINCT FROM prior.attempt_id THEN RETURN 'mismatch'; END IF;
            IF action = 'quiesce' THEN
                UPDATE public.recovery_operations SET attempt_quiesced = true WHERE operation_id = op;
                RETURN 'ok';
            END IF;
            IF action = 'finish' AND observed IS NOT NULL AND NOT prior.attempt_quiesced
                AND (prior.winner IS NULL OR prior.winner = observed) THEN
                -- Commit the verified slot and operation decision together. Never replace a prior observation.
                INSERT INTO public.recovery_reservation_winners (environment_id, generation, sequence, digest)
                    VALUES (env, dataset, slot, observed) ON CONFLICT DO NOTHING;
                IF NOT EXISTS (SELECT FROM public.recovery_reservation_winners w
                    WHERE w.environment_id = env AND w.generation = dataset AND w.sequence = slot AND w.digest = observed)
                    THEN RETURN 'mismatch'; END IF;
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
            RAISE EXCEPTION 'Recovery identity history is append-only' USING ERRCODE = '23514';
        END;
        $$
        """
}
