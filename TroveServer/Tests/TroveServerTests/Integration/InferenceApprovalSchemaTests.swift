// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import PostgresNIO
import SQLKit
import Testing
@testable import TroveServer
import Vapor


struct InferenceApprovalSchemaTests {
    private static let principals = #"[{"issuer":"https://identity.example","subject":"synthetic"}]"#
    private static let evidence = String(repeating: "a", count: 64)

    private static func connection(on database: any Database, registerRouteOn operatorSQL: (any SQLDatabase)? = nil) async throws -> UUID {
        let group = try await GroupFixtures.createGroup(on: database).requireId()
        let connection = UUID()
        let sql = try #require(database as? any SQLDatabase)
        try await sql.raw("""
            INSERT INTO inference_connections (id, group_id, label, route_id)
            VALUES (\(bind: connection), \(bind: group), 'Synthetic connection', 'registered')
            """)
            .run()
        try await Self.registerRoute(id: UUID(), routeID: "registered", on: operatorSQL ?? sql)
        return connection
    }

    private static func registerRoute(id: UUID, routeID: String, on sql: any SQLDatabase) async throws {
        try await sql.raw("""
            INSERT INTO inference_route_registrations (id, route_id, generation, route_revision, evidence_sha256, upstream_allowance_id)
            VALUES (\(bind: id), \(bind: routeID), 1, 'reviewed', \(bind: Self.evidence), 'synthetic-pool')
            """)
            .run()
    }

    private static func insert(
        connection: UUID, from start: Date, until end: Date, on sql: any SQLDatabase, scope: String = Self.principals
    ) async throws {
        try await sql.raw("""
            INSERT INTO inference_connection_approvals (
                id, connection_id, route_generation, route_revision, purpose, evidence_sha256, valid_from, valid_until, principal_scope
            )
            VALUES (\(bind: UUID()), \(bind: connection), 1, 'reviewed', 'questionnaire-authoring',
                \(bind: Self.evidence), \(bind: start), \(bind: end), \(bind: scope))
            """)
            .run()
    }

    private static func waitForOverlappingWriter(on sql: any SQLDatabase) async throws {
        let limit = ContinuousClock.now + .seconds(3)
        while ContinuousClock.now < limit {
            try await sql.raw("SELECT pg_stat_clear_snapshot()").run()
            let waiting = try await sql.raw("""
                SELECT pid FROM pg_stat_activity
                WHERE datname = current_database() AND pid <> pg_backend_pid()
                    AND pg_backend_pid() = ANY(pg_blocking_pids(pid))
                """)
                .first()
            if waiting != nil {
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(Bool(false), "Expected the second approval writer to wait on the first")
    }

    @Test
    func routeRegistrationIdentityIsUniqueAndValid() async throws {
        try await TestApp.withApp { app, _ in
            let sql = try #require(app.db as? any SQLDatabase)
            let id = try #require(UUID(uuidString: "ABCDEFAB-CDEF-4ABC-8DEF-ABCDEFABCDEF"))
            try await Self.registerRoute(id: id, routeID: "registered", on: sql)
            await #expect(throws: (any Error).self) {
                try await Self.registerRoute(id: id, routeID: "other", on: sql)
            }
            let invalidIDs: [SQLQueryString] = ["NULL", "'invalid-uuid'"]
            for invalidID in invalidIDs {
                await #expect(throws: (any Error).self) {
                    try await sql.raw("""
                        INSERT INTO inference_route_registrations
                            (id, route_id, generation, route_revision, evidence_sha256, upstream_allowance_id)
                        VALUES (\(invalidID), 'other', 1, 'reviewed', \(bind: Self.evidence), 'synthetic-pool')
                        """)
                        .run()
                }
            }
            if sql.dialect.name == "sqlite" {
                // SQLite's implicit replacement could otherwise delete the previous route with the same UUID.
                await #expect(throws: (any Error).self) {
                    try await sql.raw("""
                        INSERT OR REPLACE INTO inference_route_registrations
                            (id, route_id, generation, route_revision, evidence_sha256, upstream_allowance_id)
                        VALUES (\(bind: id.uuidString.lowercased()), 'other', 1, 'reviewed', \(bind: Self.evidence), 'synthetic-pool')
                        """)
                        .run()
                }
            }
            try await Self.registerRoute(id: UUID(), routeID: "other", on: sql)
            let original = try #require(try await sql.raw("SELECT id FROM inference_route_registrations WHERE route_id = 'registered'").first())
            #expect(try original.decode(column: "id", as: UUID.self) == id)
            #expect(try await sql.raw("SELECT route_id FROM inference_route_registrations").all().count == 2)
        }
    }

    @Test
    func routeRegistrationIdentityRemainsImmutableAcrossGenerations() async throws {
        try await TestApp.withApp { app, _ in
            let sql = try #require(app.db as? any SQLDatabase)
            let id = try #require(UUID(uuidString: "ABCDEFAB-CDEF-4ABC-8DEF-ABCDEFABCDEF"))
            try await Self.registerRoute(id: id, routeID: "registered", on: sql)
            var refusedChanges: [SQLQueryString] = [
                "id = \(bind: UUID()), generation = 2",
                "route_id = 'renamed', generation = 2",
                "upstream_allowance_id = 'changed', generation = 2"
            ]
            if sql.dialect.name == "sqlite" {
                refusedChanges.append("id = CASE WHEN id COLLATE BINARY = lower(id) THEN upper(id) ELSE lower(id) END, generation = 2")
            }
            for change in refusedChanges {
                await #expect(throws: (any Error).self) {
                    try await sql.raw("UPDATE inference_route_registrations SET \(change) WHERE route_id = 'registered'").run()
                }
            }
            try await sql.raw("""
                UPDATE inference_route_registrations SET generation = 2, route_revision = 'reviewed-2' WHERE route_id = 'registered'
                """)
                .run()
            let row = try #require(try await sql.raw("""
                SELECT id, generation, upstream_allowance_id FROM inference_route_registrations WHERE route_id = 'registered'
                """)
                .first())
            #expect(try row.decode(column: "id", as: UUID.self) == id)
            #expect(try row.decode(column: "generation", as: Int.self) == 2)
            #expect(try row.decode(column: "upstream_allowance_id", as: String.self) == "synthetic-pool")
        }
    }

    @Test
    func rejectsOverlappingApprovalsAndObjectPrincipalScopes() async throws {
        try await TestApp.withApp { app, _ in
            let connection = try await Self.connection(on: app.db)
            let sql = try #require(app.db as? any SQLDatabase)
            let start = Date(timeIntervalSince1970: 1_800_000_000)
            let end = start.addingTimeInterval(60)
            try await Self.insert(connection: connection, from: start, until: end, on: sql)
            await #expect(throws: (any Error).self) {
                try await Self.insert(connection: connection, from: start.addingTimeInterval(1), until: end, on: sql)
            }
            let object = #"{"principal":{"issuer":"https://identity.example","subject":"synthetic"}}"#
            await #expect(throws: (any Error).self) {
                try await Self.insert(connection: connection, from: end, until: end.addingTimeInterval(60), on: sql, scope: object)
            }
            try await Self.insert(connection: connection, from: end, until: end.addingTimeInterval(60), on: sql)
            #expect(try await sql.raw("SELECT id FROM inference_connection_approvals").all().count == 2)
        }
    }

    @Test(.enabled(if: Environment.get("TROVE_TEST_POSTGRES_PORT") != nil, "Requires the restricted PostgreSQL runtime login"))
    func runtimeCanInsertAdjacentApprovalsButRejectsOverlapAndNonArrays() async throws {
        try await DatabaseRuntimePrivilegesTests.withRuntime { fixture in
            try await DatabaseRuntimePrivileges.validate(on: fixture.database)
            let connection = try await Self.connection(on: fixture.database, registerRouteOn: fixture.admin)
            let sql = try #require(fixture.database as? any SQLDatabase)
            let start = Date(timeIntervalSince1970: 1_800_000_000)
            let end = start.addingTimeInterval(60)
            try await Self.insert(connection: connection, from: start, until: end, on: sql)
            await #expect {
                try await Self.insert(connection: connection, from: start.addingTimeInterval(1), until: end, on: sql)
            } throws: { error in
                let info = (error as? PSQLError)?.serverInfo
                return info?[.sqlState] == "23514" && info?[.message] == "Inference approvals cannot overlap"
            }
            let object = #"{"issuer":"https://identity.example","subject":"synthetic"}"#
            await #expect {
                try await Self.insert(connection: connection, from: end, until: end.addingTimeInterval(60), on: sql, scope: object)
            } throws: { error in
                let info = (error as? PSQLError)?.serverInfo
                return info?[.sqlState] == "23514" && info?[.constraintName] == "inference_connection_approvals_principal_scope_check"
            }
            try await Self.insert(connection: connection, from: end, until: end.addingTimeInterval(60), on: sql)
            #expect(try await sql.raw("SELECT id FROM inference_connection_approvals").all().count == 2)
        }
    }

    @Test
    func ledgerRequiresActualPrincipalObjectsWithStringFields() async throws {
        try await TestApp.withApp { app, _ in
            let sql = try #require(app.db as? any SQLDatabase)
            let object = #"{"issuer":"https://identity.example","subject":"synthetic"}"#
            let mixed = String(decoding: try JSONEncoder().encode([object]), as: UTF8.self)
            let incorrectType = #"[{"issuer":"https://identity.example","subject":123}]"#
            for (scope, allows) in [(Self.principals, true), (mixed, false), (incorrectType, false)] {
                let predicate = InferenceLedgerSchema.principalScopeAllows(
                    scope: "\(bind: scope)", issuer: "'https://identity.example'", subject: "'synthetic'", postgres: sql.dialect.name == "postgresql"
                )
                let row = try #require(try await sql.raw("SELECT \(predicate) AS allowed").first())
                #expect(try row.decode(column: "allowed", as: Bool.self) == allows)
            }
        }
    }

    @Test(.enabled(if: Environment.get("TROVE_TEST_POSTGRES_PORT") != nil, "Requires PostgreSQL time zones"))
    func approvalInstantsSurviveDifferentWriterAndReaderTimeZones() async throws {
        try await TestApp.withApp { app, _ in
            let database = app.db
            let connection = try await Self.connection(on: database)
            let start = Date(timeIntervalSince1970: 1_800_000_000)
            let end = start.addingTimeInterval(60)
            try await database.transaction { transaction in
                let sql = try #require(transaction as? any SQLDatabase)
                try await sql.raw("SET LOCAL TIME ZONE 'America/Los_Angeles'").run()
                try await Self.insert(connection: connection, from: start, until: end, on: sql)
            }
            try await database.transaction { transaction in
                let sql = try #require(transaction as? any SQLDatabase)
                try await sql.raw("SET LOCAL TIME ZONE 'Asia/Tokyo'").run()
                let result = try await sql.raw("""
                    SELECT valid_from = \(bind: start)::timestamptz AND valid_until = \(bind: end)::timestamptz AS exact
                    FROM inference_connection_approvals WHERE connection_id = \(bind: connection)
                    """)
                    .first()
                let row = try #require(result)
                #expect(try row.decode(column: "exact", as: Bool.self))
            }
        }
    }

    @Test(.enabled(if: Environment.get("TROVE_TEST_POSTGRES_PORT") != nil, "Requires independent PostgreSQL row locks"))
    func concurrentOverlappingApprovalsCommitAtMostOneRow() async throws {
        try await TestApp.withApp { app, _ in
            let database = app.db
            let connection = try await Self.connection(on: database)
            let start = Date(timeIntervalSince1970: 1_800_000_000)
            let end = start.addingTimeInterval(60)
            let waiting = try await database.transaction { transaction in
                let sql = try #require(transaction as? any SQLDatabase)
                try await Self.insert(connection: connection, from: start, until: end, on: sql)
                let second = Task {
                    let writer = try #require(database as? any SQLDatabase)
                    try await Self.insert(connection: connection, from: start, until: end, on: writer)
                }
                do {
                    try await Self.waitForOverlappingWriter(on: sql)
                } catch {
                    second.cancel()
                    throw error
                }
                return second
            }
            await #expect {
                try await waiting.value
            } throws: {
                let info = ($0 as? PSQLError)?.serverInfo
                return info?[.sqlState] == "23514" && info?[.message] == "Inference approvals cannot overlap"
            }
            let sql = try #require(database as? any SQLDatabase)
            #expect(try await sql.raw("SELECT id FROM inference_connection_approvals").all().count == 1)
        }
    }
}
