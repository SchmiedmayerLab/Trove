// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import FluentPostgresDriver
import SQLKit


enum InferenceRouteRegistration {
    /// The operator takes the exclusive counterpart before changing a registration.
    /// Callers acquire the connection lock first and check live authority after this lock.
    static func lock(_ routeID: String, on transaction: any Database) async throws {
        guard transaction.inTransaction, let sql = transaction as? any SQLDatabase else {
            throw InferenceConnectionService.Failure.unavailable
        }
        if transaction is any PostgresDatabase {
            let acquired = try await sql.raw("""
                SELECT pg_catalog.pg_advisory_xact_lock_shared(
                    pg_catalog.hashtext('trove-inference-route-registration'), pg_catalog.hashtext(\(bind: routeID)::text COLLATE "C")
                )
                WHERE pg_catalog.current_setting('transaction_isolation') = 'read committed'
                """)
                .first()
            guard acquired != nil else { throw InferenceConnectionService.Failure.unavailable }
        }
    }

    static func matches(_ routeID: String, _ route: InferenceConnectionService.Route, on sql: any SQLDatabase) async throws -> Bool {
        try await upstreamAllowanceID(routeID, route, on: sql) != nil
    }

    static func isActive(_ routeID: String, generation: Int64, on sql: any SQLDatabase) async throws -> Bool {
        let row = try await sql.raw("""
            SELECT route_id FROM inference_route_registrations
            WHERE route_id = \(bind: routeID) AND generation = \(bind: generation) AND NOT retired
            """)
            .first()
        return row != nil
    }

    static func isRetired(_ routeID: String, on sql: any SQLDatabase) async throws -> Bool {
        let row = try await sql.raw("""
            SELECT retired FROM inference_route_registrations WHERE route_id = \(bind: routeID) AND retired
            """)
            .first()
        return row != nil
    }

    /// Reads the operator's allowance from the exact active registration.
    /// Protected callers hold the registration lock or SQLite's writer lock.
    static func upstreamAllowanceID(
        _ routeID: String, _ route: InferenceConnectionService.Route, on sql: any SQLDatabase
    ) async throws -> String? {
        guard route.generation > 0 else {
            return nil
        }
        let row = try await sql.raw("""
            SELECT upstream_allowance_id FROM inference_route_registrations
            WHERE route_id = \(bind: routeID) AND generation = \(bind: route.generation)
                AND route_revision = \(bind: route.revision) AND evidence_sha256 = \(bind: route.evidenceSHA256) AND NOT retired
            """)
            .first()
        return try row?.decode(column: "upstream_allowance_id", as: String.self)
    }
}
