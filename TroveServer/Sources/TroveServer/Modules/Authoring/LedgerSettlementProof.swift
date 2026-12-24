// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Crypto
import Fluent
import FluentPostgresDriver
import FluentSQLiteDriver
import Foundation
import SQLKit
import Synchronization


/// Only the invocation that created the attempt holds the preimage.
struct LedgerSettlementProof: Sendable {
    private let secret = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0).base64EncodedString() }

    var digest: String {
        FHIRValidationClient.digest(Data(secret.utf8))
    }

    func withSettlement(
        on database: any Database,
        _ write: @escaping @Sendable (any SQLDatabase, SQLQueryString) async throws -> Void
    ) async throws {
        if let postgres = database as? any PostgresDatabase {
            // The BEFORE trigger verifies the bound preimage and restores the digest before storing the row.
            try await write(postgres.sql(queryLogLevel: nil), "\(bind: secret)")
        } else if let sqlite = database as? any SQLiteDatabase {
            // SQLite has no SQL roles or built-in SHA-256. Scope this capability to a leased connection.
            try await sqlite.withConnection { connection async throws in
                let enabled = Mutex(true)
                let digest = self.digest
                let owns = SQLiteCustomFunction("trove_owns_settlement", argumentCount: 1, indirect: true) { values in
                    values == [.text(digest)] && enabled.withLock { $0 }
                }
                try await connection.install(customFunction: owns).get()
                defer { enabled.withLock { $0 = false } }
                do {
                    try await write(connection.sql(queryLogLevel: nil), "settlement_digest")
                } catch {
                    try await connection.uninstall(customFunction: owns).get()
                    throw error
                }
                try await connection.uninstall(customFunction: owns).get()
            }
        } else {
            throw HostedAuthoringUsage.Failure.unavailable
        }
    }
}
