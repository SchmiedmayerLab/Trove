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
    }

    static func sql(on transaction: any Database, tables: [Table]) async throws -> any SQLDatabase {
        guard transaction.inTransaction, let sql = transaction as? any SQLDatabase, sql.dialect.name == "postgresql" else {
            throw Failure.unavailable
        }
        // Establish the effective order without resolving any comparison operators in the untrusted search path.
        let schemas = try await sql.raw("SELECT pg_catalog.current_schemas(true)::pg_catalog.text AS schemas").first()
        guard let order = try schemas?.decode(column: "schemas", as: String.self),
              order.utf8.elementsEqual("{pg_catalog,public}".utf8) else { throw Failure.unavailable }
        let row = try await sql.raw("""
            SELECT pg_catalog.current_setting('transaction_read_only') = 'on'
                AND pg_catalog.current_setting('transaction_isolation') = 'repeatable read'
                AND pg_catalog.current_setting('row_security') = 'off'
                AND (SELECT setting::bigint BETWEEN 1 AND 15000 FROM pg_catalog.pg_settings WHERE name = 'statement_timeout' AND unit = 'ms')
                AND (SELECT setting::bigint BETWEEN 1 AND 2000 FROM pg_catalog.pg_settings WHERE name = 'lock_timeout' AND unit = 'ms')
                AND (SELECT setting::bigint BETWEEN 1 AND 30000 FROM pg_catalog.pg_settings
                     WHERE name = 'transaction_timeout' AND unit = 'ms') AS valid
            """)
            .first()
        guard try row?.decode(column: "valid", as: Bool.self) == true else { throw Failure.unavailable }
        for table in tables {
            // Ordinary persistent public tables only. Even a bypassing owner must not qualify an RLS-protected table.
            let relation = try await sql.raw("""
                SELECT EXISTS (
                    SELECT 1 FROM pg_catalog.pg_class AS relation
                    JOIN pg_catalog.pg_namespace AS namespace ON namespace.oid = relation.relnamespace
                    WHERE namespace.nspname = 'public' AND relation.relname = \(bind: table.rawValue)
                        AND relation.relkind = 'r' AND relation.relpersistence = 'p'
                        AND NOT relation.relrowsecurity AND NOT relation.relforcerowsecurity
                        AND NOT EXISTS (SELECT 1 FROM pg_catalog.pg_inherits
                            WHERE inhparent = relation.oid OR inhrelid = relation.oid)
                        AND pg_catalog.pg_table_is_visible(relation.oid)
                ) AS valid
                """)
                .first()
            guard try relation?.decode(column: "valid", as: Bool.self) == true else { throw Failure.unavailable }
        }
        return sql
    }
}
