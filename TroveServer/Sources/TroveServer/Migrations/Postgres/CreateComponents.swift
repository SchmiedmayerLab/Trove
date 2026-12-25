//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Fluent
import FluentSQL
import SQLKit


struct CreateComponents: AsyncMigration {
    func prepare(on database: any Database) async throws {
        try await database.schema("components")
            .id()
            .field("study_id", .uuid, .required, .references("studies", "id", onDelete: .cascade))
            .field("data", .json, .required)
            .field("type", .string, .required)
            .field("name", .string, .required)
            // A questionnaire without administration languages is reported as a publication blocker.
            .field("administration", .json, .required, .sql(.default(SQLLiteral.string(#"{"languages":[]}"#))))
            .timestamps()
            .create()

        if let sql = database as? any SQLDatabase {
            try await sql.create(index: "idx_components_study_id")
                .on("components")
                .column("study_id")
                .run()
        }
    }

    func revert(on database: any Database) async throws {
        try await database.schema("components").delete()
    }
}
