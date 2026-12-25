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
import NIOSSL
import SQLKit
import Vapor


public enum DatabaseConfiguration: Sendable {
    case postgres
    case inMemory

    /// The connections that one server process can open.
    ///
    /// A process uses at most 16 + 3 + 3 + 1 = 23. Three processes run while production replaces its two, which makes 69 of the 97
    /// that PostgreSQL offers with its default of 100 and 3 reserved for superusers. The rest serves commands such as the migration,
    /// the artifact cleanup and the observation drain, and administration. Check this sum before changing a limit, the replicas
    /// or `max_connections`.
    enum ConnectionLimit {
        /// Requests, uploads and workers.
        static let requests = 16
        /// Creation, rendering and publication of exports. They can take minutes and must not use the connections of requests.
        static let exports = 3
        /// Manifests, index pages and downloads of exports, which continue while exports are prepared.
        static let exportDisclosures = 3
        /// The heartbeat of running exports.
        static let exportLease = 1
        /// Everything that a command other than `serve` does, one after another.
        static let command = 2
    }

    private static let exportsID = DatabaseID(string: "exports")
    private static let exportDisclosuresID = DatabaseID(string: "export-disclosures")
    private static let exportLeaseID = DatabaseID(string: "export-lease")
    private static let taskObservationWriterID = DatabaseID(string: "task-observation-writer")

    static func validatePrerequisites(serverVersion: Int, extensionVersion: String?, preloadLibraries: String) throws {
        let libraries = preloadLibraries.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        guard [17, 18].contains(serverVersion / 10000),
              extensionVersion.map(supportsTimescaleVersion) == true,
              libraries.contains("timescaledb") else {
            throw Abort(.internalServerError, reason: "PostgreSQL 17 or 18 with preloaded TimescaleDB 2.29.2 or later in major 2 is required")
        }
    }

    private static func supportsTimescaleVersion(_ raw: String) -> Bool {
        let parts = raw.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3,
              parts.allSatisfy({ !$0.isEmpty && $0.count <= 5 && $0.utf8.allSatisfy { (48...57).contains($0) } }) else {
            return false
        }
        let values = parts.compactMap { Int($0) }
        guard values.count == 3 else {
            return false
        }
        return values[0] == 2 && (values[1] > 29 || values[1] == 29 && values[2] >= 2)
    }

    static func configurePostgres(
        for app: Application, configuration: SQLPostgresConfiguration, requestConnections: Int = ConnectionLimit.requests
    ) {
        var configuration = configuration
        // Dates bind as UTC instants. A DATE column keeps the UTC calendar day only in a UTC session.
        configuration.coreConfiguration.options.additionalStartupParameters.append(("TimeZone", "UTC"))
        var requests = configuration
        if !app.environment.runsOneCommand {
            // An export can lock its participants for longer. The request then fails with 503 and the client repeats it,
            // instead of holding a connection that other requests need.
            requests.coreConfiguration.options.additionalStartupParameters.append(("lock_timeout", "5s"))
        }
        app.databases.use(
            .postgres(configuration: requests, maxConnectionsPerEventLoop: requestConnections), as: .psql, isDefault: true
        )
        var exports = configuration
        // An export has no size limit, so its transaction has no time limit. PostgreSQL ends one that stands still: without
        // a statement for five minutes, or in a single statement for 15 minutes.
        exports.coreConfiguration.options.additionalStartupParameters += [
            ("idle_in_transaction_session_timeout", "5min"), ("statement_timeout", "15min")
        ]
        var preparation = exports
        // Shorter than the limit for a statement, so a request that only waited for a lock is answered with 503.
        preparation.coreConfiguration.options.additionalStartupParameters.append(("lock_timeout", "10min"))
        app.databases.use(
            .postgres(configuration: preparation, maxConnectionsPerEventLoop: ConnectionLimit.exports), as: exportsID, isDefault: false
        )
        // Preparation can wait for locks. A reader must not hold a disclosure connection while another export has them.
        exports.coreConfiguration.options.additionalStartupParameters.append(("lock_timeout", "5s"))
        app.databases.use(
            .postgres(configuration: exports, maxConnectionsPerEventLoop: ConnectionLimit.exportDisclosures),
            as: exportDisclosuresID,
            isDefault: false
        )
        var lease = configuration
        // The connection serves all running exports, so a renewal skips an execution that stays locked. Other connections
        // change the same rows, so each statement reads the committed state.
        lease.coreConfiguration.options.additionalStartupParameters += [
            ("lock_timeout", "2s"), ("default_transaction_isolation", "read committed")
        ]
        app.databases.use(
            .postgres(configuration: lease, maxConnectionsPerEventLoop: ConnectionLimit.exportLease), as: exportLeaseID, isDefault: false
        )
    }

    /// The pools for export transactions, on the study database's event loop.
    static func exports(for app: Application, studyDatabase: any Database) throws -> StudyExportDatabases {
        try .init(
            preparation: database(exportsID, for: app, studyDatabase: studyDatabase),
            disclosure: database(exportDisclosuresID, for: app, studyDatabase: studyDatabase)
        )
    }

    static func exportLeaseHeartbeat(for app: Application, studyDatabase: any Database) throws -> StudyExportExecution {
        guard let sql = try database(exportLeaseID, for: app, studyDatabase: studyDatabase) as? any SQLDatabase else {
            throw AuditError.unsupportedDatabase
        }
        return StudyExportExecution(sql: sql)
    }

    /// SQLite has one database for everything.
    private static func database(_ id: DatabaseID, for app: Application, studyDatabase: any Database) throws -> any Database {
        if studyDatabase is any SQLiteDatabase {
            return studyDatabase
        }
        guard studyDatabase is any PostgresDatabase,
              app.databases.configuration(for: id) != nil,
              let database = app.databases.database(id, logger: app.logger, on: studyDatabase.eventLoop) else {
            throw AuditError.unsupportedDatabase
        }
        return database
    }

    static func configureTaskObservationWriter(for app: Application) async throws -> any Database {
        let username = "trove_task_finalization_worker_draft"
        guard app.environment.isTaskObservationDrain,
              let password = Environment.get("TASK_OBSERVATION_WORKER_DATABASE_PASSWORD"), !password.isEmpty,
              username != Environment.Database.username, password != Environment.Database.password else {
            throw Abort(.internalServerError, reason: "Distinct task observation writer credentials are required")
        }
        var configuration = try postgresConfiguration(for: app, username: username, password: password, bounded: true)
        configuration.coreConfiguration.options.additionalStartupParameters.append(("TimeZone", "UTC"))
        app.databases.use(.postgres(configuration: configuration, maxConnectionsPerEventLoop: 1), as: taskObservationWriterID, isDefault: false)
        let database = app.db(taskObservationWriterID)
        try await DatabaseRuntimePrivileges.validate(on: database, mode: .taskObservationWorkerDraft)
        return database
    }

    private static func postgresConfiguration(
        for app: Application, username: String, password: String, bounded: Bool
    ) throws -> SQLPostgresConfiguration {
        let transport = try app.outboundTransport
        var configuration = SQLPostgresConfiguration(
            hostname: Environment.Database.host,
            port: Environment.Database.port,
            username: username,
            password: password,
            database: Environment.Database.name,
            tls: transport.environment == .development ? .disable : .require(try .init(configuration: transport.tls))
        )
        if bounded {
            configuration.coreConfiguration.options.additionalStartupParameters += [
                ("lock_timeout", "2s"), ("statement_timeout", "15s"), ("transaction_timeout", "30s")
            ]
        }
        return configuration
    }

    public func configure(for app: Application) throws {
        switch self {
        case .inMemory:
            app.databases.use(.sqlite(.memory), as: .psql, isDefault: true)

        case .postgres:
            let sqlConfig = try Self.postgresConfiguration(
                for: app,
                username: Environment.Database.username,
                password: Environment.Database.password,
                bounded: app.environment.isTaskObservationDrain
            )
            Self.configurePostgres(
                for: app,
                configuration: sqlConfig,
                requestConnections: app.environment.runsOneCommand ? ConnectionLimit.command : ConnectionLimit.requests
            )
        }
    }

    /// Operators install extensions before deployment. Serving only validates the reviewed engine pair.
    public func validatePrerequisites(for app: Application, runtime: Bool = false) async throws {
        guard case .postgres = self else {
            return
        }
        // Runtime gets only a fixed, operator-owned Boolean function, not access to all server settings.
        let preload: SQLQueryString = runtime
            ? "CASE WHEN public.trove_timescale_preloaded() THEN 'timescaledb' ELSE '' END"
            : "current_setting('shared_preload_libraries')"
        guard let sql = app.db as? any SQLDatabase,
              let row = try await sql
                .raw("""
                  SELECT current_setting('server_version_num')::integer AS server_version,
                         (SELECT extversion FROM pg_extension WHERE extname = 'timescaledb') AS extension_version,
                         \(preload) AS preload_libraries
                  """)
                .first() else {
            throw Abort(.internalServerError, reason: "Database prerequisites could not be verified")
        }
        try Self.validatePrerequisites(
            serverVersion: row.decode(column: "server_version", as: Int.self),
            extensionVersion: row.decode(column: "extension_version", as: String?.self),
            preloadLibraries: row.decode(column: "preload_libraries", as: String.self)
        )
    }
}
