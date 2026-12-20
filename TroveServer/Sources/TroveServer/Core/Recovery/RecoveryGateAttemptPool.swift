// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import FluentPostgresDriver
import SQLKit
import Vapor


/// Journal attempt records use a separate bounded pool on the serving event loop. Connections are
/// released before external I/O. Configuration is opt-in until the recovery coordinator is ready.
struct RecoveryGateAttemptPool: Sendable {
    private static let id = DatabaseID(string: "recovery-attempt")
    let database: any Database

    private init(database: any Database) {
        self.database = database
    }

    static func configure(for app: Application, configuration: SQLPostgresConfiguration) {
        app.databases.use(.postgres(configuration: configuration, maxConnectionsPerEventLoop: 1), as: id, isDefault: false)
    }

    static func open(for app: Application, servingDatabase: any Database) throws -> Self {
        guard app.databases.configuration(for: id) != nil,
              let database = app.databases.database(id, logger: app.logger, on: servingDatabase.eventLoop) else {
            throw RecoveryGateError.unsupportedDatabase
        }
        return Self(database: database)
    }
}
