//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//


import Fluent
import Foundation
import SQLKit
import Vapor


struct AccountAttributeRetentionLifecycle: LifecycleHandler {
    let retention = AccountAttributeRetention()

    static func configure(for app: Application) async throws {
        guard let sql = app.db as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
        let retention = try await AccountAttributeStore.retention(on: sql)
        if let configured = try AccountAttributeSettings.retentionSeconds(Environment.get("ACCOUNT_ATTRIBUTE_RETENTION_SECONDS")),
           retention != configured * 1_000_000 {
            throw ServerError.internalServerError("Configured account attribute retention differs from the database policy")
        }
        if retention != nil {
            app.lifecycle.use(Self())
        }
    }

    func didBootAsync(_ application: Application) async throws {
        await retention.start(application)
    }

    func shutdownAsync(_ application: Application) async {
        await retention.stop()
    }
}


actor AccountAttributeRetention {
    private var task: Task<Void, Never>?

    /// Removes observations older than a configured retention period. Without one, observations stay for the account lifetime.
    static func purge(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
        guard try await AccountAttributeStore.retention(on: sql) != nil else {
            return
        }
        try await sql.raw("DELETE FROM expired_account_attribute_observations").run()
    }

    func start(_ app: Application) {
        guard task == nil else {
            return
        }
        task = Task {
            while !Task.isCancelled {
                do {
                    try await Self.purge(on: app.db)
                } catch {
                    app.logger.error(
                        "Account attribute retention sweep failed", metadata: ["errorType": .string(String(reflecting: type(of: error)))]
                    )
                }
                do { try await Task.sleep(for: .seconds(3600)) } catch { break }
            }
        }
    }

    func stop() async {
        task?.cancel()
        await task?.value
        task = nil
    }
}
