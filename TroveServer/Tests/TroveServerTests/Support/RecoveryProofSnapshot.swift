// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import SQLKit
import Testing


enum RecoveryProofSnapshot {
    static func prepare(on transaction: any Database) async throws {
        let sql = try #require(transaction as? any SQLDatabase)
        try await sql.raw("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ, READ ONLY").run()
        try await sql.raw("SET LOCAL row_security = off").run()
        try await sql.raw("SET LOCAL search_path = pg_catalog, public").run()
        try await sql.raw("SET LOCAL statement_timeout = '15s'").run()
        try await sql.raw("SET LOCAL lock_timeout = '2s'").run()
        try await sql.raw("SET LOCAL transaction_timeout = '30s'").run()
    }
}
