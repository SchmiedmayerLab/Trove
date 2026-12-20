// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import SQLKit


/// Recovery evidence reads require the externally fenced PostgreSQL snapshot, never a filtered application view.
enum RecoveryReadSnapshot {
    enum Failure: Error { case unavailable }

    enum Table: String {
        case sourceBindings = "source_bindings"
        case sourceKeys = "source_identity_keys"
        case sourceEnvelopes = "source_identity_key_envelopes"
        case inferenceConnections = "inference_connections"
        case inferenceVersions = "inference_credential_versions"
        case integrationCredentials = "integration_credentials"
        case integrationVersions = "integration_credential_versions"
        case exportJobs = "study_export_jobs"
        case exportCaptureBuilds = "study_export_capture_builds"
        case exportDispatch = "study_export_dispatch"
        case exportExecutions = "study_export_executions"
        case exportAttempts = "study_export_attempts"
        case exportIndexBuilds = "study_export_index_builds"
        case exportFiles = "study_export_files"
        case exportCaptureMembers = "study_export_capture_members"
        case exportFileMembers = "study_export_file_members"
        case studies
        case enrollments
        case participants

        static let exportLedger: [Self] = [
            .exportJobs, .exportCaptureBuilds, .exportDispatch, .exportExecutions, .exportAttempts,
            .exportIndexBuilds, .exportFiles, .exportCaptureMembers, .exportFileMembers
        ]
        static let exportClosure = exportLedger + [.studies, .enrollments, .participants]
    }

    static func sql(on transaction: any Database, tables: [Table]) async throws -> any SQLDatabase {
        try await postgresSQL(on: transaction, tables: tables, exportSnapshotMilliseconds: nil)
    }

    /// Export traversal has a larger bounded snapshot budget and also permits serializable read-only transactions.
    static func exportSQL(on transaction: any Database, maximumSnapshotMilliseconds: Int) async throws -> any SQLDatabase {
        guard (1...120_000).contains(maximumSnapshotMilliseconds) else { throw Failure.unavailable }
        return try await postgresSQL(on: transaction, tables: Table.exportClosure, exportSnapshotMilliseconds: maximumSnapshotMilliseconds)
    }

    private static func postgresSQL(
        on transaction: any Database, tables: [Table], exportSnapshotMilliseconds: Int?
    ) async throws -> any SQLDatabase {
        guard transaction.inTransaction, let sql = transaction as? any SQLDatabase, sql.dialect.name == "postgresql" else {
            throw Failure.unavailable
        }
        // Establish the effective order without resolving any comparison operators in the untrusted search path.
        guard let context = try await sql.raw("""
            SELECT pg_catalog.current_schemas(true)::pg_catalog.text AS effective_schemas,
                pg_catalog.current_schemas(false)::pg_catalog.text AS explicit_schemas,
                pg_catalog.pg_my_temp_schema()::pg_catalog.int8 AS temp_schema
            """)
            .first(), try context.decode(column: "effective_schemas", as: String.self).utf8.elementsEqual("{pg_catalog,public}".utf8) else {
            throw Failure.unavailable
        }
        if exportSnapshotMilliseconds != nil {
            guard try context.decode(column: "explicit_schemas", as: String.self).utf8.elementsEqual("{pg_catalog,public}".utf8),
                  try context.decode(column: "temp_schema", as: Int64.self) == 0 else { throw Failure.unavailable }
        }
        try await requireSettings(on: sql, exportSnapshotMilliseconds: exportSnapshotMilliseconds)
        try await requireRelations(tables, on: sql)
        return sql
    }

    private static func requireSettings(on sql: any SQLDatabase, exportSnapshotMilliseconds: Int?) async throws {
        // Even the trusted public namespace can contain a more-specific overload.
        // Read settings with qualified operators and make comparisons in Swift.
        guard let row = try await sql.raw("""
            SELECT pg_catalog.current_setting('transaction_read_only') AS read_only,
                   pg_catalog.current_setting('transaction_isolation') AS isolation,
                   pg_catalog.current_setting('row_security') AS row_security,
                   (SELECT setting::pg_catalog.int8 FROM pg_catalog.pg_settings
                        WHERE name OPERATOR(pg_catalog.=) 'statement_timeout' AND unit OPERATOR(pg_catalog.=) 'ms') AS statement_ms,
                   (SELECT setting::pg_catalog.int8 FROM pg_catalog.pg_settings
                        WHERE name OPERATOR(pg_catalog.=) 'lock_timeout' AND unit OPERATOR(pg_catalog.=) 'ms') AS lock_ms,
                   (SELECT setting::pg_catalog.int8 FROM pg_catalog.pg_settings
                        WHERE name OPERATOR(pg_catalog.=) 'transaction_timeout' AND unit OPERATOR(pg_catalog.=) 'ms') AS transaction_ms
            """)
            .first(), try row.decode(column: "read_only", as: String.self) == "on",
            try row.decode(column: "row_security", as: String.self) == "off",
            let statement = try row.decode(column: "statement_ms", as: Int?.self),
            let lock = try row.decode(column: "lock_ms", as: Int?.self),
            let transaction = try row.decode(column: "transaction_ms", as: Int?.self),
            statement > 0, lock > 0, transaction > 0 else { throw Failure.unavailable }
        let isolation = try row.decode(column: "isolation", as: String.self)
        if let maximum = exportSnapshotMilliseconds {
            guard ["repeatable read", "serializable"].contains(isolation), statement <= min(60_000, maximum),
                  lock <= min(15_000, statement), transaction <= maximum else { throw Failure.unavailable }
        } else {
            guard isolation == "repeatable read", statement <= 15_000, lock <= 2_000, transaction <= 30_000 else { throw Failure.unavailable }
        }
    }

    private static func requireRelations(_ tables: [Table], on sql: any SQLDatabase) async throws {
        for table in tables {
            // Ordinary persistent public tables only. Even a bypassing owner must not qualify an RLS-protected table.
            let relation = try await sql.raw("""
                SELECT EXISTS (
                    SELECT 1 FROM pg_catalog.pg_class AS relation
                    JOIN pg_catalog.pg_namespace AS namespace ON namespace.oid OPERATOR(pg_catalog.=) relation.relnamespace
                    WHERE namespace.nspname OPERATOR(pg_catalog.=) 'public'
                        AND relation.relname::pg_catalog.text OPERATOR(pg_catalog.=) \(bind: table.rawValue)
                        AND relation.relkind OPERATOR(pg_catalog.=) 'r' AND relation.relpersistence OPERATOR(pg_catalog.=) 'p'
                        AND NOT relation.relrowsecurity AND NOT relation.relforcerowsecurity
                        AND NOT EXISTS (SELECT 1 FROM pg_catalog.pg_inherits
                            WHERE inhparent OPERATOR(pg_catalog.=) relation.oid OR inhrelid OPERATOR(pg_catalog.=) relation.oid)
                        AND pg_catalog.pg_table_is_visible(relation.oid)
                ) AS valid
                """)
                .first()
            guard try relation?.decode(column: "valid", as: Bool.self) == true else { throw Failure.unavailable }
        }
    }
}
