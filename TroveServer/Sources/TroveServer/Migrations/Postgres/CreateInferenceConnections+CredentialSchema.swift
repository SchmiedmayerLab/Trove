// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import SQLKit


extension CreateInferenceConnections {
    static func credentialTable(forPostgres: Bool, tableStorage: SQLQueryString) -> SQLQueryString {
        let versionType: SQLQueryString = forPostgres ? "NUMERIC" : "BLOB"
        // SQLite stores UUIDs as text. Treat both spellings of the same revision as one key.
        let revisionCollation: SQLQueryString = forPostgres ? "" : "COLLATE NOCASE"
        let opaqueText: SQLQueryString = forPostgres ? #"TEXT COLLATE "C""# : "BLOB COLLATE BINARY"
        let awsByteChecks: SQLQueryString = forPostgres
            ? "CHECK (aws_secret_version !~ '[^A-Za-z0-9_-]'), CHECK (aws_secret_arn !~ '[^A-Za-z0-9:_/-]'),"
            : """
            CHECK (aws_secret_version IS NULL OR (typeof(aws_secret_version) = 'text'
                AND instr(aws_secret_version, char(0)) = 0 AND aws_secret_version NOT GLOB '*[^A-Za-z0-9_-]*')),
            CHECK (aws_secret_arn IS NULL OR (typeof(aws_secret_arn) = 'text'
                AND instr(aws_secret_arn, char(0)) = 0 AND aws_secret_arn NOT GLOB '*[^A-Za-z0-9:_/-]*')),
            """
        let credentialUUIDChecks: SQLQueryString = forPostgres ? "" : """
            CHECK (typeof(id) = 'text' AND instr(id, char(0)) = 0 AND id GLOB \(literal: sqliteUUIDPattern)),
            CHECK (
                activation_audit_id IS NULL OR (
                    typeof(activation_audit_id) = 'text' AND instr(activation_audit_id, char(0)) = 0
                    AND activation_audit_id GLOB \(literal: sqliteUUIDPattern)
                )
            ),
            """
        return """
        CREATE TABLE inference_credential_versions (
            id UUID \(revisionCollation) PRIMARY KEY NOT NULL,
            connection_id UUID NOT NULL REFERENCES inference_connections(id) ON DELETE RESTRICT,
            secret_resource TEXT NOT NULL CHECK (length(secret_resource) BETWEEN 1 AND 320),
            secret_version \(versionType),
            aws_secret_version \(opaqueText) CHECK (aws_secret_version = lower(CAST(id AS TEXT))),
            aws_secret_arn \(opaqueText) CHECK (length(aws_secret_arn) BETWEEN 1 AND 512),
            last_four TEXT CHECK (last_four IS NULL OR length(last_four) = 4),
            state TEXT NOT NULL,
            created_at TIMESTAMP NOT NULL,
            activation_audit_id UUID UNIQUE REFERENCES audit_events(id) ON DELETE RESTRICT,
            \(credentialUUIDChecks)
            \(awsByteChecks)
            UNIQUE (secret_resource, secret_version),
            UNIQUE (secret_resource, aws_secret_version),
            CHECK (aws_secret_arn IS NULL OR secret_resource LIKE 'aws-secrets-manager/%'),
            CHECK (secret_version IS NULL OR (secret_version > 0 AND secret_resource LIKE 'projects/%')),
            CHECK (aws_secret_version IS NULL OR aws_secret_arn IS NOT NULL),
            CHECK (
                (state IN ('dispatching', 'uncertain', 'not-sent') AND secret_version IS NULL
                    AND aws_secret_version IS NULL AND last_four IS NULL)
                OR (state IN ('confirmed', 'active', 'retired', 'orphan') AND ((secret_version IS NOT NULL) <> (aws_secret_version IS NOT NULL)))
            ),
            CHECK ((activation_audit_id IS NOT NULL) = (state IN ('active', 'retired')))
        ) \(tableStorage)
        """
    }

    // SQLite can omit implicit REPLACE deletes from DELETE triggers. Reject such conflicts before the write.
    static func sqlitePreventReplacement(isUpdate: Bool) -> SQLQueryString {
        let trigger: SQLQueryString = isUpdate ? "inference_credential_no_update_replacement" : "inference_credential_no_insert_replacement"
        let operation: SQLQueryString = isUpdate ? "UPDATE" : "INSERT"
        let ignoringOriginal: SQLQueryString = isUpdate ? "previous.id <> OLD.id AND" : ""
        return """
        CREATE TRIGGER \(trigger) BEFORE \(operation) ON inference_credential_versions
        WHEN EXISTS (
            SELECT 1 FROM inference_credential_versions AS previous
            WHERE \(ignoringOriginal) (
                previous.id = NEW.id
                OR previous.activation_audit_id = NEW.activation_audit_id
                OR (previous.secret_resource = NEW.secret_resource AND (
                    previous.secret_version = NEW.secret_version OR previous.aws_secret_version = NEW.aws_secret_version
                ))
                OR (previous.connection_id = NEW.connection_id AND (
                    (previous.state IN ('dispatching', 'uncertain', 'confirmed') AND NEW.state IN ('dispatching', 'uncertain', 'confirmed'))
                    OR (previous.state = 'active' AND NEW.state = 'active')
                ))
            )
        )
        BEGIN SELECT RAISE(ABORT, 'Inference credential history must be retained'); END
        """
    }
}
