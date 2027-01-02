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
import Testing
@testable import TroveServer
import Vapor


@Suite(.enabled(if: Environment.get("TROVE_TEST_POSTGRES_PORT") != nil, "Requires an isolated PostgreSQL test database"))
struct RecoveredArtifactQueryTests {
    /// PostgreSQL resolves every column and operator without rows, so a column that a migration renames or retypes fails here.
    @Test
    func snapshotQueryMatchesTheMigratedSchema() async throws {
        let repository = URL(fileURLWithPath: #filePath).appendingPathComponent("../../../../..").standardized
        let file = try String(
            contentsOf: repository.appendingPathComponent("TroveInfrastructure/tools/recovery_artifacts.sql"), encoding: .utf8
        )
        // The driver sends one statement at a time. The file's session settings and catalog guard precede the query.
        let start = try #require(file.range(of: "\nWITH registry AS")).lowerBound
        let end = try #require(file.range(of: ";\nCOMMIT;", range: start..<file.endIndex)).lowerBound
        let query = String(file[start..<end])
        try await TestApp.withApp { app, _ in
            try await app.db.transaction { transaction in
                let sql = try #require(transaction as? any SQLDatabase)
                try await sql.raw("SET LOCAL search_path = pg_catalog").run()
                let rows = try await sql.raw(SQLQueryString(query)).all()
                #expect(rows.count == 1)
            }
        }
    }
}
