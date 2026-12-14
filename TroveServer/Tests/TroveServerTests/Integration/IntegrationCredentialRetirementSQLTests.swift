// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import FluentPostgresDriver
import Foundation
import SQLKit
import Testing
@testable import TroveServer
import Vapor


struct IntegrationCredentialRetirementSQLTests {
    private enum Rollback: Error {
        case requested
    }

    private static let context = AuditEvent.Context(
        actor: .init(issuer: "https://identity.example", subject: "custody-sql-fixture")
    )

    static func checkRetirement(on database: any Database) async throws {
        let credential = UUID()
        let current = UUID()
        let replacement = UUID()
        let original = activation(credential: credential, version: current)
        let premature = activation(credential: credential, version: replacement)
        let mismatched = [
            activation(credential: UUID(), version: replacement),
            activation(credential: credential, version: UUID()),
            activation(credential: credential, version: replacement, group: UUID()),
            AuditEvent(
                context: context,
                action: .platformIntegrationCredentialRevoked,
                scope: .platform,
                target: .init(id: credential, version: replacement.uuidString.lowercased())
            )
        ]
        try await seedRotation(credential: credential, current: current, replacement: replacement, original: original, on: database)
        try await database.transaction { transaction in
            for event in mismatched + [premature] {
                try await AuditRepository.recordMutation(event, on: transaction)
            }
        }

        let sql = try #require(database as? any SQLDatabase)
        await expectDenied(retirement(current, receipt: premature.id), on: sql)
        try await confirm(version: replacement, providerVersion: "2", on: sql)
        await expectDenied("""
            UPDATE integration_credential_versions SET state = 'retired' WHERE id = \(bind: current)
            """, on: sql)
        for receipt in [UUID(), original.id] + mismatched.map(\.id) {
            await expectDenied(retirement(current, receipt: receipt), on: sql)
        }
        try await expectVersion(current, state: "active", on: sql, activation: original.id)
        try await expectVersion(replacement, state: "confirmed", on: sql)

        let rolledBack = activation(credential: credential, version: replacement)
        try await checkRollback(rolledBack, current: current, on: database)
        try await expectVersion(current, state: "active", on: sql, activation: original.id)
        try await expectVersion(replacement, state: "confirmed", on: sql)

        let receipt = activation(credential: credential, version: replacement)
        try await database.transaction { transaction in
            let sql = try #require(transaction as? any SQLDatabase)
            try await AuditRepository.recordMutation(receipt, on: transaction)
            try await sql.raw(retirement(current, receipt: receipt.id)).run()
        }
        await expectDenied(retirement(current, receipt: premature.id), on: sql)
        await expectDenied(retirement(replacement, receipt: receipt.id), on: sql)
        try await expectVersion(current, state: "retired", on: sql, activation: original.id, retirement: receipt.id)
        try await expectVersion(replacement, state: "active", on: sql, activation: receipt.id)
    }

    private static func checkRollback(_ rolledBack: AuditEvent, current: UUID, on database: any Database) async throws {
        await #expect(throws: Rollback.requested) {
            try await database.transaction { transaction in
                let sql = try #require(transaction as? any SQLDatabase)
                try await AuditRepository.recordMutation(rolledBack, on: transaction)
                try await sql.raw(retirement(current, receipt: rolledBack.id)).run()
                throw Rollback.requested
            }
        }
        let sql = try #require(database as? any SQLDatabase)
        #expect(try await sql.raw("SELECT id FROM audit_events WHERE id = \(bind: rolledBack.id)").all().isEmpty)
    }

    private static func seedRotation(
        credential: UUID, current: UUID, replacement: UUID, original: AuditEvent, on database: any Database
    ) async throws {
        try await database.transaction { transaction in
            let sql = try #require(transaction as? any SQLDatabase)
            try await IntegrationCredentialRepository.createPlatformCredential(
                id: credential,
                label: "SQL custody fixture",
                target: .init(adapter: "fixture", target: "rotation", revision: "1", operation: "rotate"),
                on: transaction,
                refreshAuthority: { { context } }
            )
            try await insertDispatch(credential: credential, version: current, on: sql)
            try await confirm(version: current, providerVersion: "1", on: sql)
            try await AuditRepository.recordMutation(original, on: transaction)
            try await sql.raw("""
                UPDATE integration_credential_versions SET state = 'active', activation_audit_id = \(bind: original.id)
                WHERE id = \(bind: current)
                """)
                .run()
            try await insertDispatch(credential: credential, version: replacement, on: sql)
        }
    }

    private static func activation(credential: UUID, version: UUID, group: UUID? = nil) -> AuditEvent {
        .init(
            context: context,
            action: group == nil ? .platformIntegrationCredentialActivated : .integrationCredentialActivated,
            scope: group.map { .group(groupID: $0) } ?? .platform,
            target: .init(id: credential, version: version.uuidString.lowercased())
        )
    }

    private static func insertDispatch(credential: UUID, version: UUID, on sql: any SQLDatabase) async throws {
        try await sql.raw("""
            INSERT INTO integration_credential_versions (id, credential_id, secret_resource, state)
            VALUES (\(bind: version), \(bind: credential), 'projects/1/secrets/retirement-sql-fixture', 'dispatching')
            """)
            .run()
    }

    private static func confirm(version: UUID, providerVersion: String, on sql: any SQLDatabase) async throws {
        try await sql.raw("""
            UPDATE integration_credential_versions SET state = 'confirmed', secret_version = \(bind: providerVersion) WHERE id = \(bind: version)
            """)
            .run()
    }

    private static func retirement(_ version: UUID, receipt: UUID) -> SQLQueryString {
        """
        UPDATE integration_credential_versions SET state = 'retired', retirement_audit_id = \(bind: receipt)
        WHERE id = \(bind: version)
        """
    }

    private static func expectDenied(_ statement: SQLQueryString, on sql: any SQLDatabase) async {
        await #expect {
            try await sql.raw(statement).run()
        } throws: { error in
            if sql.dialect.name == "postgresql" {
                return (error as? PSQLError)?.serverInfo?[.sqlState] == "23514"
            }
            return String(describing: error).contains("Invalid integration credential transition")
        }
    }

    private static func expectVersion(
        _ id: UUID, state: String, on sql: any SQLDatabase, activation: UUID? = nil, retirement: UUID? = nil
    ) async throws {
        let result = try await sql.raw("""
            SELECT state, activation_audit_id, retirement_audit_id FROM integration_credential_versions WHERE id = \(bind: id)
            """)
            .first()
        let row = try #require(result)
        #expect(try row.decode(column: "state", as: String.self) == state)
        #expect(try row.decode(column: "activation_audit_id", as: UUID?.self) == activation)
        #expect(try row.decode(column: "retirement_audit_id", as: UUID?.self) == retirement)
    }

    @Test(.enabled(if: Environment.get("TROVE_TEST_POSTGRES_PORT") == nil))
    func sqliteRetirementRequiresTheExactReplacementReceipt() async throws {
        try await TestApp.withApp { app, _ in
            try await Self.checkRetirement(on: app.db)
        }
    }
}


extension DatabaseRuntimePrivilegesTests {
    @Test
    func runtimeRetirementRequiresTheExactReplacementReceipt() async throws {
        try await Self.withRuntime { fixture in
            try await DatabaseRuntimePrivileges.validate(on: fixture.database)
            try await IntegrationCredentialRetirementSQLTests.checkRetirement(on: fixture.database)
        }
    }
}
