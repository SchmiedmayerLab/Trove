//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Fluent
import FluentPostgresDriver
import SQLKit


/// No cascading foreign keys: deleting domain objects must not silently erase their history.
/// Guards prevent routine modification, not a database administrator disabling the guards.
struct CreateAuditEvents: AsyncMigration {
    enum RollbackError: Error, Equatable {
        case retainedHistory
    }

    /// Reserves task observation accept and grant audits to the PostgreSQL finalization writer.
    var taskObservationFinalization = false

    func prepare(on database: any Database) async throws {
        // Fluent does not supply an outer migration transaction. Never leave a
        // partially created table without its append-only guards after failure.
        try await database.transaction { transaction in
            guard let sql = transaction as? any SQLDatabase else {
                throw AuditError.unsupportedDatabase
            }
            let isPostgres = transaction is any PostgresDatabase
            try await createTable(on: sql, isPostgres: isPostgres)
            try await sql.raw("CREATE INDEX audit_events_study_time ON audit_events (study_id, group_id, occurred_at, id)").run()
            try await sql.raw("""
                CREATE INDEX audit_events_participant_source_time
                ON audit_events (participant_id, source_binding_id, occurred_at, id)
                """)
                .run()
            try await sql.raw("""
                CREATE UNIQUE INDEX audit_events_platform_default_revision ON audit_events (lower(CAST(target_id AS TEXT)))
                WHERE action = 'inference.platform.default.changed'
                """)
                .run()
            if isPostgres {
                try await preparePostgresGuards(on: sql)
                if taskObservationFinalization {
                    try await Self.fenceTaskObservationAudits(on: sql)
                }
            } else {
                guard !taskObservationFinalization else { throw AuditError.unsupportedDatabase }
                try await prepareSQLiteGuards(on: sql)
            }
        }
    }

    private func createTable(on sql: any SQLDatabase, isPostgres: Bool) async throws {
        let timestamp: SQLQueryString = isPostgres ? "TIMESTAMPTZ" : "REAL"
        // SQLite insert conflicts must be covered by the no-replacement trigger.
        let tableStorage: SQLQueryString = isPostgres ? "" : "WITHOUT ROWID"
        try await sql.raw("""
            CREATE TABLE audit_events (
                id UUID PRIMARY KEY,
                occurred_at \(timestamp) NOT NULL,
                actor_issuer TEXT NOT NULL,
                actor_subject TEXT NOT NULL,
                initiator_issuer TEXT,
                initiator_subject TEXT,
                executing_client_id TEXT,
                delegation_id UUID,
                action TEXT NOT NULL,
                scope_kind TEXT NOT NULL,
                study_id UUID,
                group_id UUID,
                participant_id UUID,
                source_binding_id UUID,
                provider_registration_id UUID,
                target_id UUID NOT NULL,
                target_version TEXT,
                inference_dispatch TEXT CHECK (inference_dispatch IS NULL OR (
                    action IN ('authoring.job.disclosure', 'inference.connection.check.intent')
                    AND length(inference_dispatch) BETWEEN 1 AND 4096)),
                outcome TEXT NOT NULL,
                correlation_id UUID NOT NULL,
                application_revision TEXT,
                account_attribute_receipt_id UUID GENERATED ALWAYS AS (
                    CASE WHEN action = 'account.attribute.disclosed' THEN target_id END
                ) STORED REFERENCES account_attribute_disclosures(receipt_id) DEFERRABLE INITIALLY DEFERRED,
                CONSTRAINT audit_events_scope CHECK (\(unsafeRaw: scopeConstraint())),
                CONSTRAINT audit_events_action_scope CHECK (\(unsafeRaw: actionScopeConstraint()))
            ) \(tableStorage)
            """)
            .run()
        try await sql.raw("""
            CREATE UNIQUE INDEX audit_account_attribute_receipt ON audit_events (account_attribute_receipt_id)
            WHERE account_attribute_receipt_id IS NOT NULL
            """)
            .run()
    }

    /// Each scope kind admits only the identifiers that belong to it.
    private func scopeConstraint() -> String {
        """
        (scope_kind = 'study' AND study_id IS NOT NULL
            AND participant_id IS NULL AND source_binding_id IS NULL AND provider_registration_id IS NULL)
        OR (scope_kind = 'platform' AND outcome = 'succeeded' AND study_id IS NULL AND group_id IS NULL
            AND participant_id IS NULL AND source_binding_id IS NULL AND provider_registration_id IS NULL
            AND delegation_id IS NULL AND initiator_issuer IS NULL AND initiator_subject IS NULL)
        OR (scope_kind = 'group' AND outcome = 'succeeded' AND study_id IS NULL AND group_id IS NOT NULL
            AND participant_id IS NULL AND source_binding_id IS NULL AND provider_registration_id IS NULL)
        OR (scope_kind = 'participant_source' AND study_id IS NULL AND group_id IS NULL
            AND participant_id IS NOT NULL AND source_binding_id IS NOT NULL AND provider_registration_id IS NULL)
        OR (scope_kind = 'provider_registration' AND study_id IS NULL AND group_id IS NULL
            AND participant_id IS NULL AND source_binding_id IS NULL AND provider_registration_id IS NOT NULL)
        OR (scope_kind = 'participant_provider' AND study_id IS NULL AND group_id IS NULL
            AND participant_id IS NOT NULL AND source_binding_id IS NULL AND provider_registration_id IS NOT NULL)
        """
    }

    /// Canonical fresh schema and application share one closed action catalog.
    /// Values are compile-time enum constants, never request-provided SQL fragments.
    private func actionScopeConstraint() -> String {
        let scopes: [AuditEvent.Scope.Kind] = [.study, .group, .platform, .participantSource, .providerRegistration, .participantProvider]
        return scopes.map { scope in
            let actions = AuditEvent.Action.allCases.filter { $0.scopeKind == scope }
                .map { "'\($0.rawValue)'" }
                .joined(separator: ", ")
            return "(scope_kind = '\(scope.rawValue)' AND action IN (\(actions)))"
        }
        .joined(separator: " OR ")
    }

    func revert(on database: any Database) async throws {
        try await database.transaction { transaction in
            guard let sql = transaction as? any SQLDatabase else {
                throw AuditError.unsupportedDatabase
            }
            if transaction is any PostgresDatabase {
                // Block concurrent appends between the retention check and schema removal.
                try await sql.raw("LOCK TABLE audit_events IN ACCESS EXCLUSIVE MODE").run()
            }
            let row = try await sql.raw("SELECT COUNT(*) AS count FROM audit_events").first()
            guard let row, try row.decode(column: "count", as: Int.self) == 0 else {
                throw RollbackError.retainedHistory
            }
            try await transaction.schema("audit_events").delete()
            if transaction is any PostgresDatabase {
                try await sql.raw("DROP FUNCTION trove_reject_audit_mutation()").run()
                if taskObservationFinalization {
                    try await sql.raw("DROP FUNCTION public.trove_fence_task_observation_audit()").run()
                }
            }
        }
    }

    private func preparePostgresGuards(on sql: any SQLDatabase) async throws {
        try await sql.raw("""
            CREATE FUNCTION trove_reject_audit_mutation() RETURNS trigger AS $$
            BEGIN
                RAISE EXCEPTION 'Audit history is append-only';
            END;
            $$ LANGUAGE plpgsql
            """)
            .run()
        try await sql.raw("""
            CREATE TRIGGER audit_events_no_mutation BEFORE UPDATE OR DELETE OR TRUNCATE
            ON audit_events FOR EACH STATEMENT EXECUTE FUNCTION trove_reject_audit_mutation()
            """)
            .run()
    }

    private func prepareSQLiteGuards(on sql: any SQLDatabase) async throws {
        // SQLite can replace a row without firing its delete trigger.
        try await sql.raw("""
            CREATE TRIGGER audit_events_no_replace BEFORE INSERT ON audit_events
            WHEN EXISTS (SELECT 1 FROM audit_events WHERE id = NEW.id
                OR account_attribute_receipt_id = NEW.account_attribute_receipt_id)
            BEGIN SELECT RAISE(ABORT, 'Audit history is append-only'); END
            """)
            .run()
        let selectionAction = AuditEvent.Action.inferenceCredentialSelectionChanged.rawValue
        // SQLite binds Swift UUIDs as uppercase text, and audit ID comparisons use binary collation.
        let uuidPattern = [8, 4, 4, 4, 12].map { String(repeating: "[0-9A-F]", count: $0) }.joined(separator: "-")
        try await sql.raw("""
            CREATE UNIQUE INDEX audit_events_inference_selection_id ON audit_events (lower(CAST(id AS TEXT)))
            WHERE action = \(literal: selectionAction)
            """)
            .run()
        try await sql.raw("""
            CREATE TRIGGER audit_events_inference_selection_uuid BEFORE INSERT ON audit_events
            WHEN NEW.action = \(literal: selectionAction) AND (
                typeof(NEW.id) <> 'text' OR length(CAST(NEW.id AS BLOB)) <> 36 OR NEW.id NOT GLOB \(literal: uuidPattern)
            )
            BEGIN SELECT RAISE(ABORT, 'Inference credential selection requires a canonical UUID audit ID'); END
            """)
            .run()
        try await sql.raw("""
            CREATE TRIGGER audit_events_no_update BEFORE UPDATE ON audit_events
            BEGIN SELECT RAISE(ABORT, 'Audit history is append-only'); END
            """)
            .run()
        try await sql.raw("""
            CREATE TRIGGER audit_events_no_delete BEFORE DELETE ON audit_events
            BEGIN SELECT RAISE(ABORT, 'Audit history is append-only'); END
            """)
            .run()
        // SQLite can replace a row without running its delete trigger.
        try await sql.raw("""
            CREATE TRIGGER audit_events_no_replacement BEFORE INSERT ON audit_events
            WHEN EXISTS (SELECT 1 FROM audit_events WHERE id = NEW.id)
                OR (NEW.action = 'inference.platform.default.changed' AND EXISTS (
                    SELECT 1 FROM audit_events WHERE action = 'inference.platform.default.changed'
                        AND lower(CAST(target_id AS TEXT)) = lower(CAST(NEW.target_id AS TEXT))
                ))
                OR EXISTS (
                    SELECT 1 FROM audit_events WHERE action = \(literal: selectionAction)
                        AND lower(CAST(id AS TEXT)) = lower(CAST(NEW.id AS TEXT))
                )
                OR (NEW.action = \(literal: selectionAction) AND EXISTS (
                    SELECT 1 FROM audit_events WHERE lower(CAST(id AS TEXT)) = lower(CAST(NEW.id AS TEXT))
                ))
            BEGIN SELECT RAISE(ABORT, 'Audit history is append-only'); END
            """)
            .run()
    }
}


extension CreateAuditEvents {
    private static func fenceTaskObservationAudits(on sql: any SQLDatabase) async throws {
        try await sql.raw(fenceAudit).run()
        try await sql.raw("REVOKE ALL ON FUNCTION public.trove_fence_task_observation_audit() FROM PUBLIC").run()
        try await sql.raw("""
            CREATE TRIGGER task_observation_audit_admission BEFORE INSERT ON public.audit_events FOR EACH ROW
            WHEN (NEW.action IN ('clinical.event.accepted', 'study.data.granted'))
            EXECUTE FUNCTION public.trove_fence_task_observation_audit()
            """)
            .run()
        try await sql.raw("ALTER TABLE public.audit_events ENABLE ALWAYS TRIGGER task_observation_audit_admission").run()
    }
}


extension CreateAuditEvents {
    private static let fenceAudit: SQLQueryString = """
        CREATE FUNCTION public.trove_fence_task_observation_audit() RETURNS trigger
        LANGUAGE plpgsql SET search_path = pg_catalog AS $$
        BEGIN
            IF current_user = 'trove_task_finalization_owner_draft' AND session_user = 'trove_task_finalization_worker_draft' THEN
                RETURN NEW;
            END IF;
            IF (NEW.action = 'clinical.event.accepted' AND (
                EXISTS (
                    SELECT 1 FROM public.source_bindings s WHERE s.id = NEW.source_binding_id AND s.kind = 'task-response-worker'
                ) OR EXISTS (
                    SELECT 1 FROM public.clinical_events h JOIN public.source_bindings s ON s.id = h.source_id
                    WHERE h.id = NEW.target_id AND s.kind = 'task-response-worker'
                )
            )) OR (NEW.action = 'study.data.granted' AND EXISTS (
                SELECT 1 FROM public.study_data_grants g JOIN public.source_bindings s ON s.id = g.source_id
                WHERE g.id = NEW.target_id AND s.kind = 'task-response-worker'
            )) THEN RAISE EXCEPTION 'Task observation audit requires the bound writer' USING ERRCODE = '23514'; END IF;
            RETURN NEW;
        END;
        $$
        """
}
