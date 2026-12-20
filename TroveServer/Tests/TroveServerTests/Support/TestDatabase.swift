//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Fluent
import FluentPostgresDriver
import FluentSQLiteDriver
import Foundation
import SQLKit
@testable import TroveServer
import Vapor


/// Optional real-store lane. Only freshly generated databases on a loopback test server
/// are created or dropped; production database environment variables are never read.
enum TestDatabase {
    private struct CreatedDatabases: StorageKey {
        typealias Value = [String]
    }

    private struct SQLiteDirectory: StorageKey {
        typealias Value = URL
    }

    private static let adminID = DatabaseID(string: "test-admin")

    static var expectedMigrationNames: [String] {
        [
            CreateGroups().name,
            CreateTeamMemberships().name,
            CreateResearcherIdentities().name,
            CreateStudy().name,
            CreateStudyGrants().name,
            CreateStudyDelegations().name,
            CreateAuthoringJobs().name,
            CreateComponents().name,
            CreateComponentSchedules().name,
            CreateStoredArtifacts().name,
            CreatePublishedStudies().name,
            CreateStudyPublicationCandidates().name,
            CreateParticipants().name,
            CreateNotificationDevices().name,
            CreateProviderRegistrations().name,
            CreateSourceBindings().name,
            CreateSourceIdentityKeys().name,
            CreateSourceInstallations().name,
            CreateInvitationCodes().name,
            CreateEnrollments().name,
            CreateTaskOccurrences().name,
            CreateCollectionOmissions().name,
            CreateStudyExports().name,
            CreateStudyExportBrowserDownloads().name,
            CreateRecoveryGates().name,
            CreateEnrollmentConsents().name,
            CreateAccountAttributeObservations().name,
            CreateNativeReconciliations().name,
            CreateTaskCompletions().name,
            CreateTaskObservationDerivations().name,
            ProtectTaskHistory().name,
            CreateStudyLifecycles().name,
            CreateAuditEvents().name,
            CreateClinicalEvents().name,
            CreateRecordingTransfers().name,
            CreateProviderConnections().name,
            AddPublicationReadiness().name,
            CreateIntegrationCredentials().name,
            CreateInferenceConnections().name,
            CreateInferenceCredentialCommands().name,
            CreateHostedAuthoringAttempts().name,
            CreateInferencePlatformDefault().name,
            CreateInferenceDefaultEligibility().name,
            CreateQuestionnaireLanguageApprovals().name
        ].sorted()
    }

    static func configure(for app: Application, repeatableReadDefault: Bool = false, postgresConnectionsPerEventLoop: Int = 2) async throws {
        guard let rawPort = Environment.get("TROVE_TEST_POSTGRES_PORT") else {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("trove-test-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            app.storage[SQLiteDirectory.self] = directory
            app.databases.use(.sqlite(.file(directory.appendingPathComponent("authority.sqlite3").path)), as: .psql)
            return
        }
        guard let port = Int(rawPort), (1024...65535).contains(port) else {
            throw Abort(.internalServerError, reason: "Invalid isolated test database port")
        }
        func configuration(database: String) -> SQLPostgresConfiguration {
            .init(
                hostname: "127.0.0.1",
                port: port,
                username: "trove_test",
                password: "trove_test",
                database: database,
                tls: .disable
            )
        }
        app.databases.use(.postgres(configuration: configuration(database: "postgres")), as: adminID, isDefault: false)
        guard let admin = app.db(adminID) as? any SQLDatabase else {
            throw Abort(.internalServerError, reason: "PostgreSQL test driver unavailable")
        }
        let identifier = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let name = "trove_test_\(identifier)_core"
        try await admin.raw("CREATE DATABASE \(ident: name)").run()
        app.storage[CreatedDatabases.self] = [name]
        if repeatableReadDefault {
            try await admin.raw("ALTER DATABASE \(ident: name) SET default_transaction_isolation TO 'repeatable read'").run()
        }
        // Two leases on the application's single loop preserve real concurrent-transaction tests.
        DatabaseConfiguration.configurePostgres(
            for: app, configuration: configuration(database: name), maxConnectionsPerEventLoop: postgresConnectionsPerEventLoop
        )
        RecoveryGateAttemptPool.configure(for: app, configuration: configuration(database: name))
        guard let core = app.db as? any SQLDatabase else {
            throw Abort(.internalServerError, reason: "Timescale test driver unavailable")
        }
        // Test setup is the operator only for this invocation's freshly created database.
        try await core.raw("CREATE EXTENSION IF NOT EXISTS timescaledb").run()
        try await DatabaseConfiguration.postgres.validatePrerequisites(for: app)
    }

    static func sqliteDirectory(for app: Application) -> URL? {
        app.storage[SQLiteDirectory.self]
    }

    /// Rejects every later audit insert, as failed audit storage would. Credential custody
    /// references audit rows, so the table stays in place with its history and guards.
    /// SQLite reports a trigger's `RAISE` as a constraint failure, which callers map to a
    /// conflict, so its trigger reads a missing table to fail like unavailable storage.
    static func rejectAuditInserts(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else {
            throw Abort(.internalServerError, reason: "SQL test driver unavailable")
        }
        if database is any PostgresDatabase {
            try await sql.raw("""
                CREATE TRIGGER reject_audit_insert BEFORE INSERT ON audit_events FOR EACH ROW
                EXECUTE FUNCTION trove_reject_audit_mutation()
                """)
                .run()
        } else {
            try await sql.raw("""
                CREATE TRIGGER reject_audit_insert BEFORE INSERT ON audit_events
                BEGIN SELECT 1 FROM audit_storage_unavailable; END
                """)
                .run()
        }
    }

    /// Observe the disposable database when both of its application connections are in use.
    static func postgresObserver(for app: Application) throws -> (sql: any SQLDatabase, databaseName: String) {
        guard let databaseName = app.storage[CreatedDatabases.self]?.first,
              let sql = app.db(adminID) as? any SQLDatabase else {
            throw Abort(.internalServerError, reason: "No disposable PostgreSQL database to observe")
        }
        return (sql, databaseName)
    }

    /// Stops the application and all of its pools, then opens its existing disposable
    /// database in a new application. No schema creation, data copying, or reseeding occurs.
    static func withRestartedApplication(
        _ original: Application,
        _ test: @escaping @Sendable (Application) async throws -> Void
    ) async throws {
        let directory = original.storage[SQLiteDirectory.self]
        let names = original.storage[CreatedDatabases.self]
        let restarted = try await TestApp.makeApplication()
        do {
            if let directory {
                restarted.databases.use(.sqlite(.file(directory.appendingPathComponent("authority.sqlite3").path)), as: .psql)
                restarted.storage[SQLiteDirectory.self] = directory
            } else if let names, names.count == 1, let name = names.first,
                      let port = Environment.get("TROVE_TEST_POSTGRES_PORT").flatMap(Int.init), (1024...65535).contains(port) {
                func configuration(_ database: String) -> SQLPostgresConfiguration {
                    .init(hostname: "127.0.0.1", port: port, username: "trove_test", password: "trove_test", database: database, tls: .disable)
                }
                DatabaseConfiguration.configurePostgres(for: restarted, configuration: configuration(name), maxConnectionsPerEventLoop: 2)
                RecoveryGateAttemptPool.configure(for: restarted, configuration: configuration(name))
                restarted.databases.use(.postgres(configuration: configuration("postgres")), as: adminID, isDefault: false)
                restarted.storage[CreatedDatabases.self] = names
            } else {
                throw Abort(.internalServerError, reason: "No owned disposable database to reopen")
            }
            // Transfer cleanup ownership before stopping the old application's pools.
            original.storage[SQLiteDirectory.self] = nil
            original.storage[CreatedDatabases.self] = nil
            try await original.asyncShutdown()
            try await test(restarted)
        } catch {
            do {
                try await shutdown(restarted)
            } catch {
                restarted.logger.error("Restarted test application cleanup failed; disposable data may remain")
            }
            throw error
        }
        try await shutdown(restarted)
    }

    /// PostgreSQL removal needs the live admin pool; SQLite removal needs every pool closed.
    static func shutdown(_ app: Application) async throws {
        let directory = sqliteDirectory(for: app)
        var cleanupError: (any Error)?
        do {
            try await dropPostgresDatabases(for: app)
        } catch {
            cleanupError = error
        }
        do {
            if !app.didShutdown {
                try await app.asyncShutdown()
            }
            // Capture before shutdown clears storage. Remove only this invocation's
            // directory, including SQLite journal files, never driver-wide paths.
            if let directory {
                try FileManager.default.removeItem(at: directory)
            }
        } catch {
            if cleanupError != nil {
                app.logger.error("Additional isolated test database shutdown failure")
            } else {
                cleanupError = error
            }
        }
        if let cleanupError {
            throw cleanupError
        }
    }

    private static func dropPostgresDatabases(for app: Application) async throws {
        guard let names = app.storage[CreatedDatabases.self], !names.isEmpty else {
            return
        }
        guard let admin = app.db(adminID) as? any SQLDatabase else {
            throw Abort(.internalServerError, reason: "PostgreSQL test cleanup unavailable")
        }
        // Tests have completed. Prevent idle pools or Timescale workers from reconnecting
        // while FORCE closes their sessions. Only this invocation's exact owned names are affected.
        for name in names {
            try await admin.raw("ALTER DATABASE \(ident: name) ALLOW_CONNECTIONS false").run()
            // Wait for backend termination before DROP's shorter internal wait. Timescale
            // workers can otherwise still be exiting after FORCE sends its signals.
            try await admin.raw("""
                SELECT pg_terminate_backend(pid, 10000)
                FROM pg_stat_activity WHERE datname = \(bind: name)
                """)
                .run()
            try await admin.raw("DROP DATABASE IF EXISTS \(ident: name) WITH (FORCE)").run()
        }
        app.storage[CreatedDatabases.self] = nil
    }
}
