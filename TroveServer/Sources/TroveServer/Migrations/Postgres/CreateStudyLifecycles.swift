// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import FluentSQL
import SQLKit


/// Adds the lifecycle state of published studies and its append-only transition history.
///
/// The state lives in its own table so that participant work can share-lock it after its participant and enrollment
/// locks without waiting on, or deadlocking with, researcher operations that lock the study row first.
struct CreateStudyLifecycles: AsyncMigration {
    enum RollbackError: Error, Equatable { case retainedHistory }

    func prepare(on database: any Database) async throws {
        try await database.transaction { transaction in
            guard let sql = transaction as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
            try await transaction.schema(StudyLifecycle.schema)
                .field("study_id", .uuid, .identifier(auto: false), .references("studies", "id", onDelete: .restrict))
                .field("version", .int64, .required, .sql(unsafeRaw: "CHECK (version > 0)"))
                .field("recruitment_closed_at", .datetime)
                .field("paused_at", .datetime)
                .field("data_collection_closed_at", .datetime)
                .field("archived_at", .datetime)
                // A closed study is not paused, closing data collection closes recruitment, and only a closed study is archived.
                .constraint(.custom(SQLConstraint(
                    algorithm: SQLTableConstraintAlgorithm.check(SQLRaw("""
                        (data_collection_closed_at IS NULL OR (paused_at IS NULL AND recruitment_closed_at IS NOT NULL))
                            AND (archived_at IS NULL OR data_collection_closed_at IS NOT NULL)
                        """)),
                    name: SQLIdentifier("study_lifecycle_states")
                )))
                .create()
            let commands = StudyLifecycle.Command.allCases.map { "'\($0.rawValue)'" }.joined(separator: ", ")
            try await transaction.schema(StudyLifecycle.Transition.schema)
                .id()
                .field("study_id", .uuid, .required, .references(StudyLifecycle.schema, "study_id", onDelete: .restrict))
                .field("version", .int64, .required, .sql(unsafeRaw: "CHECK (version > 1)"))
                .field("command", .string, .required, .sql(unsafeRaw: "CHECK (command IN (\(commands)))"))
                .field("reason", .string, .required, .sql(unsafeRaw: "CHECK (length(reason) BETWEEN 1 AND 2000)"))
                .field("policy_reference", .string, .sql(unsafeRaw: "CHECK (length(policy_reference) BETWEEN 1 AND 512)"))
                .field("command_id", .uuid, .required)
                .field("occurred_at", .datetime, .required)
                .unique(on: "study_id", "version", name: "study_lifecycle_transition_version")
                .unique(on: "study_id", "command_id", name: "study_lifecycle_transition_command")
                .create()
            try await sql.raw("""
                INSERT INTO study_lifecycles (study_id, version)
                SELECT DISTINCT study_id, 1 FROM published_studies
                """)
                .run()
            try await protect(on: sql)
        }
    }

    func revert(on database: any Database) async throws {
        try await database.transaction { transaction in
            guard let sql = transaction as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
            guard try await sql.raw("SELECT id FROM study_lifecycle_transitions LIMIT 1").all().isEmpty else {
                throw RollbackError.retainedHistory
            }
            try await transaction.schema(StudyLifecycle.Transition.schema).delete()
            try await transaction.schema(StudyLifecycle.schema).delete()
            if sql.dialect.name == "postgresql" {
                try await sql.raw("DROP FUNCTION trove_reject_lifecycle_transition_mutation()").run()
            }
        }
    }

    private func protect(on sql: any SQLDatabase) async throws {
        if sql.dialect.name == "postgresql" {
            try await sql.raw("""
                CREATE FUNCTION trove_reject_lifecycle_transition_mutation() RETURNS trigger AS $$
                BEGIN
                    RAISE EXCEPTION 'Lifecycle history is append-only' USING ERRCODE = '23514';
                END;
                $$ LANGUAGE plpgsql
                """)
                .run()
            try await sql.raw("""
                CREATE TRIGGER study_lifecycle_transitions_no_mutation BEFORE UPDATE OR DELETE OR TRUNCATE
                ON study_lifecycle_transitions FOR EACH STATEMENT EXECUTE FUNCTION trove_reject_lifecycle_transition_mutation()
                """)
                .run()
        } else {
            for operation in ["UPDATE", "DELETE"] {
                try await sql.raw("""
                    CREATE TRIGGER study_lifecycle_transitions_no_\(unsafeRaw: operation.lowercased()) BEFORE \(unsafeRaw: operation)
                    ON study_lifecycle_transitions BEGIN SELECT RAISE(ABORT, 'Lifecycle history is append-only'); END
                    """)
                    .run()
            }
        }
    }
}
