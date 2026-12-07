//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Fluent
import FluentPostgresDriver
import FluentSQL
import SQLKit


/// Source records that collection omitted, their registered reasons and the exact consents each one falls under.
/// An omission carries no clinical content; its study targets are authorized like record outputs and are append-only.
struct CreateCollectionOmissions: AsyncMigration {
    enum RollbackError: Error { case retainedOmission }

    // Runtime admission and the export seal both read this indexed study prefix.
    static func latestAdmission(study: SQLQueryString, schema: String? = nil) -> SQLQueryString {
        let targets: SQLQueryString = schema.map { "\(ident: $0).collection_omission_targets" } ?? "collection_omission_targets"
        return "SELECT COALESCE(MAX(admission_ordinal), 0) FROM \(targets) WHERE study_id = \(study)"
    }

    static func admissionOrderLock(study: SQLQueryString) -> SQLQueryString {
        "pg_advisory_xact_lock(hashtextextended('collection_omission_admissions:' || (\(study))::uuid::text, 0))"
    }

    func prepare(on database: any Database) async throws {
        try await database.transaction { transaction in
            try await createOmissions(on: transaction)
            try await createReasons(on: transaction)
            try await createTargets(on: transaction)
            guard let sql = transaction as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
            try await sql.raw("CREATE INDEX collection_omission_targets_study ON collection_omission_targets (study_id, omission_id)").run()
            try await sql.raw("CREATE INDEX collection_omissions_received ON collection_omissions (received_at, id)").run()
            try await sql.raw("""
                CREATE INDEX collection_omission_provider_lookup
                ON collection_omissions (source_id, source_type_identifier, profile, effective_start, id)
                WHERE provider_connection_id IS NOT NULL
                """)
                .run()
            try await protectAdmissionOrder(on: sql)
        }
    }

    private func createOmissions(on database: any Database) async throws {
        let schema = database.schema("collection_omissions")
            .id()
            .field("source_id", .uuid, .required)
            .field("participant_id", .uuid, .required)
            .field("provider_connection_id", .uuid)
            .field("omission_id", .uuid, .required)
            .field("kind", .string, .required, .sql(unsafeRaw: "CHECK (kind IN ('record-refused', 'fields-omitted'))"))
            .field("profile", .string, .required, .sql(unsafeRaw: "CHECK (length(profile) BETWEEN 1 AND 512)"))
            .field(
                "source_type_identifier", .string, .required, .sql(unsafeRaw: "CHECK (length(source_type_identifier) BETWEEN 1 AND 512)")
            )
            .field("record_system", .string, .required, .sql(unsafeRaw: "CHECK (length(record_system) BETWEEN 1 AND 1024)"))
            .field("record_value", .string, .required, .sql(unsafeRaw: "CHECK (length(record_value) BETWEEN 1 AND 256)"))
            .field("effective_start", .datetime, .required)
            .field("effective_end", .datetime)
            .field("content_sha256", .string, .required, .sql(unsafeRaw: "CHECK (length(content_sha256) = 64)"))
            .field("received_at", .datetime, .required)
            .unique(on: "source_id", "omission_id")
            .unique(on: "id", "participant_id", name: "collection_omission_owner")
            .foreignKey(
                ["source_id", "participant_id"],
                references: "source_bindings",
                ["id", "participant_id"],
                onDelete: .restrict,
                name: "collection_omission_source_owner_fk"
            )
            .foreignKey(
                ["provider_connection_id", "source_id", "participant_id"],
                references: "provider_connections",
                ["id", "source_id", "participant_id"],
                onDelete: .restrict,
                name: "collection_omission_provider_origin_fk"
            )
        try await createImmutableRows(schema, on: database)
    }

    private func createReasons(on database: any Database) async throws {
        let schema = database.schema("collection_omission_reasons")
            .field("omission_id", .uuid, .required, .references("collection_omissions", "id", onDelete: .restrict))
            .field("ordinal", .int, .required, .sql(unsafeRaw: "CHECK (ordinal BETWEEN 0 AND 128)"))
            .field("code", .string, .required, .sql(unsafeRaw: "CHECK (length(code) BETWEEN 1 AND 128)"))
            .field("location", .string, .required, .sql(unsafeRaw: "CHECK (length(location) BETWEEN 1 AND 256)"))
            .compositeIdentifier(over: "omission_id", "ordinal")
        if let sql = database as? any SQLDatabase, sql.dialect.name == "sqlite" {
            schema.constraint(.sql(unsafeRaw: "CHECK (typeof(ordinal) = 'integer')"))
        }
        try await createImmutableRows(schema, on: database)
    }

    private func createTargets(on database: any Database) async throws {
        let schema = database.schema("collection_omission_targets")
            .field("omission_id", .uuid, .required)
            .field("consent_id", .uuid, .required)
            .field("enrollment_id", .uuid, .required)
            .field("study_id", .uuid, .required)
            .field("participant_id", .uuid, .required)
            .field("publication_id", .uuid, .required)
            .field("revision", .int, .required, .sql(unsafeRaw: "CHECK (revision > 0)"))
            .field("accepted_at", .datetime, .required)
            .field("admission_ordinal", .int64, .required, .sql(unsafeRaw: "CHECK (admission_ordinal > 0)"))
            .unique(on: "study_id", "admission_ordinal", name: "collection_omission_admission_order")
            .compositeIdentifier(over: "omission_id", "consent_id")
            .foreignKey(
                ["omission_id", "participant_id"],
                references: "collection_omissions",
                ["id", "participant_id"],
                onDelete: .restrict,
                name: "collection_omission_target_owner_fk"
            )
            .foreignKey(
                ["consent_id", "enrollment_id", "revision"],
                references: "enrollment_consents",
                ["id", "enrollment_id", "revision"],
                onDelete: .restrict,
                name: "collection_omission_target_consent_fk"
            )
            .foreignKey(
                ["publication_id", "study_id", "revision"],
                references: "published_studies",
                ["id", "study_id", "revision"],
                onDelete: .restrict,
                name: "collection_omission_target_publication_fk"
            )
            .foreignKey(
                ["enrollment_id", "study_id", "participant_id"],
                references: "enrollments",
                ["id", "study_id", "participant_id"],
                onDelete: .restrict,
                name: "collection_omission_target_enrollment_fk"
            )
        try await createImmutableRows(schema, on: database)
    }

    private func createImmutableRows(_ schema: SchemaBuilder, on database: any Database) async throws {
        if let sql = database as? any SQLDatabase, sql.dialect.name == "sqlite" {
            // Keep SQLite's pre-insert rowid sentinel outside the persisted key space.
            schema.constraint(.sql(unsafeRaw: "CHECK (rowid > 0)"))
        }
        try await schema.create()
    }

    private func protectAdmissionOrder(on sql: any SQLDatabase) async throws {
        if sql.dialect.name == "sqlite" {
            try await protectSQLiteAdmission(on: sql)
        } else {
            try await protectPostgresAdmission(on: sql)
        }
    }

    private func protectSQLiteAdmission(on sql: any SQLDatabase) async throws {
        try await protectSQLiteReceipt(on: sql)
        try await sql.raw("""
            CREATE TRIGGER collection_omission_target_requires_reason BEFORE INSERT ON collection_omission_targets
            WHEN NOT EXISTS (SELECT 1 FROM collection_omission_reasons WHERE omission_id = NEW.omission_id)
            BEGIN SELECT RAISE(ABORT, 'Omission target requires a receipt reason'); END
            """)
            .run()
        let previous = Self.latestAdmission(study: "NEW.study_id", schema: "main")
        try await sql.raw("""
            CREATE TRIGGER collection_omission_admission_order BEFORE INSERT ON collection_omission_targets
            WHEN typeof(NEW.admission_ordinal) <> 'integer' OR NEW.admission_ordinal <> (\(previous)) + 1
                OR EXISTS (SELECT 1 FROM collection_omission_targets
                    WHERE rowid = NEW.rowid OR (omission_id = NEW.omission_id AND consent_id = NEW.consent_id))
            BEGIN SELECT RAISE(ABORT, 'Omission target must append to the study admission order'); END
            """)
            .run()
        try await sql.raw("""
            CREATE TRIGGER collection_omission_reasons_before_admission BEFORE INSERT ON collection_omission_reasons
            WHEN EXISTS (SELECT 1 FROM collection_omission_targets WHERE omission_id = NEW.omission_id)
                OR EXISTS (SELECT 1 FROM collection_omission_reasons
                    WHERE rowid = NEW.rowid OR (omission_id = NEW.omission_id AND ordinal = NEW.ordinal))
            BEGIN SELECT RAISE(ABORT, 'Omission reasons are immutable after admission'); END
            """)
            .run()
        for table in ["collection_omission_targets", "collection_omission_reasons"] {
            for action in ["update", "delete"] {
                try await sql.raw("""
                    CREATE TRIGGER \(ident: table + "_no_" + action) BEFORE \(unsafeRaw: action) ON \(ident: table)
                    BEGIN SELECT RAISE(ABORT, 'Omission evidence is immutable'); END
                    """)
                    .run()
            }
        }
    }

    private func protectPostgresAdmission(on sql: any SQLDatabase) async throws {
        try await createPostgresAdmissionFunction(on: sql)
        try await sql.raw("""
            CREATE TRIGGER collection_omission_receipt_guard BEFORE INSERT OR UPDATE OR DELETE ON public.collection_omissions
            FOR EACH ROW EXECUTE FUNCTION public.trove_check_omission_admission_order()
            """)
            .run()
        for (table, trigger) in [
            ("collection_omission_targets", "collection_omission_admission_order"),
            ("collection_omission_reasons", "collection_omission_reasons_before_admission")
        ] {
            try await sql.raw("""
                CREATE TRIGGER \(ident: trigger) BEFORE INSERT OR UPDATE OR DELETE ON public.\(ident: table)
                FOR EACH ROW EXECUTE FUNCTION public.trove_check_omission_admission_order()
                """)
                .run()
        }
    }

    func revert(on database: any Database) async throws {
        try await database.transaction { transaction in
            guard let sql = transaction as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
            if transaction is any PostgresDatabase {
                try await sql.raw("LOCK TABLE collection_omissions IN ACCESS EXCLUSIVE MODE").run()
            }
            guard let row = try await sql.raw("SELECT COUNT(*) AS count FROM collection_omissions").first(),
                  try row.decode(column: "count", as: Int.self) == 0 else { throw RollbackError.retainedOmission }
            try await transaction.schema("collection_omission_targets").delete()
            try await transaction.schema("collection_omission_reasons").delete()
            try await transaction.schema("collection_omissions").delete()
            if sql.dialect.name != "sqlite" {
                try await sql.raw("DROP FUNCTION public.trove_check_omission_admission_order()").run()
            }
        }
    }
}


extension CreateCollectionOmissions {
    private static let postgresReceiptGuard: SQLQueryString = """
        -- Updates and deletes hold the same receipt row lock as target admission.
        IF TG_OP <> 'INSERT'
            AND EXISTS (SELECT 1 FROM public.collection_omission_targets WHERE omission_id = OLD.id) THEN
            RAISE EXCEPTION 'Admitted omission receipt is immutable' USING ERRCODE = '23514';
        END IF;
        IF TG_OP = 'DELETE' THEN
            RETURN OLD;
        END IF;
        IF NOT EXISTS (
            SELECT 1 FROM public.source_bindings
            WHERE id = NEW.source_id AND (kind = 'server-worker') = (NEW.provider_connection_id IS NOT NULL)
        ) THEN
            RAISE EXCEPTION 'Omission provider origin must match its source kind' USING ERRCODE = '23514';
        END IF;
        RETURN NEW;
        """

    private func protectSQLiteReceipt(on sql: any SQLDatabase) async throws {
        // REPLACE can delete an admitted row without firing its delete trigger.
        let conflicts: SQLQueryString = """
            receipt.rowid = NEW.rowid OR receipt.id = NEW.id
            OR (receipt.source_id = NEW.source_id AND receipt.omission_id = NEW.omission_id)
            """
        let oldReceipt: SQLQueryString = "receipt.id = OLD.id"
        let guards: [(String, SQLQueryString)] = [
            ("insert", conflicts), ("update", "\(oldReceipt) OR \(conflicts)"), ("delete", oldReceipt)
        ]
        let checkOrigin: SQLQueryString = """
            SELECT RAISE(ABORT, 'Omission provider origin must match its source kind')
            WHERE NOT EXISTS (
                SELECT 1 FROM source_bindings
                WHERE id = NEW.source_id AND (kind = 'server-worker') = (NEW.provider_connection_id IS NOT NULL)
            );
            """
        for (operation, protectedRows) in guards {
            let checkNewOrigin: SQLQueryString = operation == "delete" ? "" : checkOrigin
            try await sql.raw("""
                CREATE TRIGGER \(ident: "collection_omission_receipt_guard_" + operation)
                BEFORE \(unsafeRaw: operation) ON collection_omissions
                BEGIN
                    SELECT RAISE(ABORT, 'Admitted omission receipt is immutable')
                    WHERE EXISTS (
                        SELECT 1 FROM collection_omissions receipt
                        JOIN collection_omission_targets target ON target.omission_id = receipt.id
                        WHERE \(protectedRows)
                    );
                    \(checkNewOrigin)
                END
                """)
                .run()
        }
    }

    private func createPostgresAdmissionFunction(on sql: any SQLDatabase) async throws {
        let lock = Self.admissionOrderLock(study: "NEW.study_id")
        let previous = Self.latestAdmission(study: "NEW.study_id", schema: "public")
        try await sql.raw("""
            CREATE FUNCTION public.trove_check_omission_admission_order() RETURNS trigger
            LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
            BEGIN
                IF TG_TABLE_NAME <> 'collection_omissions' AND TG_OP <> 'INSERT' THEN
                    RAISE EXCEPTION 'Omission evidence is immutable' USING ERRCODE = '23514';
                END IF;
                IF (TG_TABLE_NAME <> 'collection_omissions' OR TG_OP <> 'INSERT')
                    AND current_setting('transaction_isolation') NOT IN ('read committed', 'read uncommitted') THEN
                    RAISE EXCEPTION 'Omission admission requires a fresh receipt view' USING ERRCODE = '40001';
                END IF;
                IF TG_TABLE_NAME = 'collection_omissions' THEN
                    \(Self.postgresReceiptGuard)
                END IF;
                -- Take study before receipt, in the same order as server admission.
                IF TG_TABLE_NAME = 'collection_omission_targets' THEN
                    PERFORM \(lock);
                END IF;
                -- Serialize reason writes with first admission of this receipt.
                PERFORM 1 FROM public.collection_omissions WHERE id = NEW.omission_id FOR NO KEY UPDATE;
                IF NOT FOUND THEN
                    RAISE EXCEPTION 'Omission evidence requires a visible receipt' USING ERRCODE = '23503';
                END IF;
                IF TG_TABLE_NAME = 'collection_omission_reasons' THEN
                    IF EXISTS (SELECT 1 FROM public.collection_omission_targets WHERE omission_id = NEW.omission_id) THEN
                        RAISE EXCEPTION 'Omission reasons are immutable after admission' USING ERRCODE = '23514';
                    END IF;
                    RETURN NEW;
                END IF;
                IF NOT EXISTS (SELECT 1 FROM public.collection_omission_reasons WHERE omission_id = NEW.omission_id) THEN
                    RAISE EXCEPTION 'Omission target requires a receipt reason' USING ERRCODE = '23514';
                END IF;
                IF NEW.admission_ordinal IS DISTINCT FROM (\(previous)) + 1 THEN
                    RAISE EXCEPTION 'Omission target must append to the study admission order' USING ERRCODE = '23514';
                END IF;
                RETURN NEW;
            END;
            $$
            """)
            .run()
        try await sql.raw("REVOKE ALL ON FUNCTION public.trove_check_omission_admission_order() FROM PUBLIC").run()
    }
}
