// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit


/// Installs the finalization routines, the privileges of the isolated principals and their checker in one PostgreSQL transaction.
///
/// With finalization enabled, the migrations that create the audit, clinical, recording and task observation tables define
/// the finalization triggers. This step attaches nothing to those tables. It runs separately because the privileges and the
/// checker cover the complete schema and must be granted and verified together, after every table exists.
struct CreateTaskObservationFinalization: AsyncMigration {
    /// Trigger predicate that matches every writer except the isolated finalization definer in a worker session.
    static let otherWriters: SQLQueryString = """
        current_user <> 'trove_task_finalization_owner_draft' OR session_user <> 'trove_task_finalization_worker_draft'
        """
    /// Trigger predicate that matches only the isolated finalization definer in a worker session.
    static let finalizationWriter: SQLQueryString = """
        current_user = 'trove_task_finalization_owner_draft' AND session_user = 'trove_task_finalization_worker_draft'
        """

    /// None of the routines this step installs exists yet.
    private static let routinesAbsent: SQLQueryString = """
        SELECT NOT EXISTS (
            SELECT 1 FROM pg_catalog.pg_proc f JOIN pg_catalog.pg_namespace n ON n.oid = f.pronamespace
            WHERE n.nspname = 'public' AND f.proname IN (
                'trove_require_task_observation_receipt', 'trove_bind_task_observation_header',
                'trove_lock_task_observation_write_draft', 'trove_require_task_observation_policy_draft',
                'trove_write_task_observation_draft'
            )
        )
        """

    static func requirePrivilegedInstaller(on sql: any SQLDatabase) async throws {
        try await sql.raw("""
            DO $$
            BEGIN
                IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_roles WHERE rolname = current_user AND rolsuper)
                    OR NOT EXISTS (
                        SELECT 1 FROM pg_catalog.pg_roles WHERE rolname = 'trove_task_finalization_owner_draft'
                            AND NOT rolcanlogin
                    )
                    OR NOT EXISTS (
                        SELECT 1 FROM pg_catalog.pg_roles WHERE rolname = 'trove_task_finalization_worker_draft'
                            AND rolcanlogin
                    )
                THEN
                    RAISE EXCEPTION 'Task observation finalization requires the isolated principals and a privileged operator';
                END IF;
            END;
            $$;
            """)
            .run()
    }

    static func installationSQL() throws -> String {
        guard let resource = Bundle.module.url(forResource: "CreateTaskObservationFinalization", withExtension: "sql") else {
            throw ServerError.conflict("Task observation finalization installation SQL is missing")
        }
        return try String(contentsOf: resource, encoding: .utf8)
    }

    func prepare(on database: any Database) async throws {
        let installation = try Self.installationSQL()
        try await database.transaction { transaction in
            guard let sql = transaction as? any SQLDatabase, sql.dialect.name == "postgresql" else {
                throw AuditError.unsupportedDatabase
            }
            try await sql.raw("""
                SELECT pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtext('trove-runtime-provisioning'))
                """)
                .run()
            let state = try await sql.raw("""
                SELECT pg_catalog.to_regprocedure('public.trove_check_task_observation_finalization()') IS NOT NULL AS installed,
                    (\(Self.routinesAbsent)) AS absent,
                    (\(DatabaseRuntimePrivileges.taskObservationFinalizationClosed)) AS closed
                """)
                .first()
            guard let state else { throw AuditError.unsupportedDatabase }
            // Fluent records a successful migration after prepare returns. Recheck the exact installed contract on retry.
            if try state.decode(column: "installed", as: Bool.self) {
                try await DatabaseRuntimePrivileges.requireTaskObservationFinalization(on: sql)
                return
            }
            guard try !state.decode(column: "closed", as: Bool.self) else {
                throw ServerError.conflict("Task observation finalization requires a database created with finalization enabled")
            }
            guard try state.decode(column: "absent", as: Bool.self) else {
                throw ServerError.conflict("Task observation finalization is partially installed")
            }
            try await Self.requirePrivilegedInstaller(on: sql)
            try await Self.installReceipt(on: sql)
            try await Self.installHeader(on: sql)
            try await sql.raw("\(unsafeRaw: installation)").run()
            try await DatabaseRuntimePrivileges.requireTaskObservationFinalization(on: sql)
        }
    }

    func revert(on database: any Database) async throws {
        throw ServerError.conflict("Task observation custody requires a reviewed operator rollback")
    }
}
