// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit


/// Installs the receipt fence, header transition and complete graph in one PostgreSQL transaction.
struct CreateTaskObservationFinalization: AsyncMigration {
    private static func requirePrivilegedInstaller(on sql: any SQLDatabase) async throws {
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

    func prepare(on database: any Database) async throws {
        guard let resource = Bundle.module.url(forResource: "CreateTaskObservationFinalization", withExtension: "sql") else {
            throw ServerError.conflict("Task observation finalization installation SQL is missing")
        }
        let installation = try String(contentsOf: resource, encoding: .utf8)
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
                    (\(DatabaseRuntimePrivileges.taskObservationFinalizationCanInstall)) AS can_install
                """)
                .first()
            guard let state else { throw AuditError.unsupportedDatabase }
            // Fluent records a successful migration after prepare returns. Recheck the exact installed contract on retry.
            if try state.decode(column: "installed", as: Bool.self) {
                try await DatabaseRuntimePrivileges.requireTaskObservationFinalization(on: sql)
                return
            }
            guard try state.decode(column: "can_install", as: Bool.self) else {
                throw ServerError.conflict("Task observation finalization is partially installed or the closed schema differs")
            }
            try await Self.requirePrivilegedInstaller(on: sql)
            try await CreateTaskObservationFinalizationGate().prepare(on: transaction)
            try await CreateTaskObservationTransition().prepare(on: transaction)
            try await sql.raw("\(unsafeRaw: installation)").run()
            try await DatabaseRuntimePrivileges.requireTaskObservationFinalization(on: sql)
        }
    }

    func revert(on database: any Database) async throws {
        throw ServerError.conflict("Task observation custody requires a reviewed operator rollback")
    }
}
