//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Fluent
import SQLKit


/// People recorded at sign-in, so the invitation form can complete their names and identities.
/// One row per account; a later sign-in refreshes it.
struct CreateResearcherIdentities: AsyncMigration {
    func prepare(on database: any Database) async throws {
        try await database.transaction { transaction in
            guard let sql = transaction as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
            try await transaction.schema("researcher_identities")
                .field("issuer", .string, .required)
                .field("subject", .string, .required)
                .field("identity_kind", .string, .required)
                .field("identity", .string, .required)
                .field("email", .string)
                .field("display_name", .string)
                .field("first_seen_at", .datetime, .required)
                .field("last_seen_at", .datetime, .required)
                .compositeIdentifier(over: "issuer", "subject")
                .constraint(.custom(SQLConstraint(algorithm: SQLTableConstraintAlgorithm.check(SQLRaw("""
                    identity_kind IN ('account', 'email')
                    AND length(issuer) BETWEEN 1 AND 2048 AND length(subject) BETWEEN 1 AND 255
                    AND length(identity) BETWEEN 1 AND 320
                    AND (email IS NULL OR length(email) BETWEEN 1 AND 254)
                    AND (display_name IS NULL OR length(display_name) BETWEEN 1 AND 255)
                    AND last_seen_at >= first_seen_at
                    """)), name: SQLIdentifier("researcher_identities_valid"))))
                .create()
            try await sql.raw("CREATE INDEX researcher_identities_identity ON researcher_identities (identity_kind, identity)").run()
            try await sql.raw("CREATE INDEX researcher_identities_last_seen ON researcher_identities (last_seen_at)").run()
        }
    }

    func revert(on database: any Database) async throws {
        try await database.schema("researcher_identities").delete()
    }
}
