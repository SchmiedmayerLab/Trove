//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Fluent
import SQLKit


/// Team memberships that Trove grants, the invitations that grant them, and the names of the initial teams that the
/// server provisioned from `INITIAL_TEAMS`.
/// The server never deletes rows, so audit targets stay resolvable. A removal, revocation or acceptance sets its time
/// and actor once; triggers refuse any other change. Deleting a team deletes its rows but not its initial team record.
struct CreateTeamMemberships: AsyncMigration {
    /// Only an active membership changes, and only its role or its removal.
    private static let membershipUpdate = """
        NEW.id = OLD.id AND NEW.group_id = OLD.group_id AND NEW.member_issuer = OLD.member_issuer
        AND NEW.member_subject = OLD.member_subject AND NEW.created_at = OLD.created_at AND OLD.removed_at IS NULL
        AND NEW.version = OLD.version + 1
        """

    /// Only a pending invitation changes, and only by its revocation or acceptance.
    private static let invitationUpdate = """
        NEW.id = OLD.id AND NEW.group_id = OLD.group_id AND NEW.identity_kind = OLD.identity_kind
        AND NEW.identity = OLD.identity AND NEW.role = OLD.role AND NEW.created_by_issuer = OLD.created_by_issuer
        AND NEW.created_by_subject = OLD.created_by_subject AND NEW.created_at = OLD.created_at
        AND NEW.expires_at = OLD.expires_at AND OLD.revoked_at IS NULL AND OLD.accepted_at IS NULL
        """

    func prepare(on database: any Database) async throws {
        try await database.transaction { transaction in
            guard let sql = transaction as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
            try await self.createMemberships(on: transaction, sql: sql)
            try await self.createInvitations(on: transaction, sql: sql)
            try await self.createInitialTeams(on: transaction)
            let membershipMessage = "Team memberships change only by a role change or removal"
            try await RowUpdateGuard.create(table: "team_memberships", admits: Self.membershipUpdate, message: membershipMessage, on: transaction)
            let invitationMessage = "Team invitations change only by revocation or acceptance"
            try await RowUpdateGuard.create(table: "team_invitations", admits: Self.invitationUpdate, message: invitationMessage, on: transaction)
        }
    }


    func revert(on database: any Database) async throws {
        try await database.schema("initial_teams").delete()
        try await database.schema("team_invitations").delete()
        try await database.schema("team_memberships").delete()
        try await RowUpdateGuard.drop(table: "team_invitations", on: database)
        try await RowUpdateGuard.drop(table: "team_memberships", on: database)
    }

    private func createMemberships(on database: any Database, sql: any SQLDatabase) async throws {
        try await database.schema("team_memberships")
            .id()
            .field("group_id", .uuid, .required, .references("groups", "id", onDelete: .cascade))
            .field("member_issuer", .string, .required)
            .field("member_subject", .string, .required)
            .field("role", .string, .required)
            .field("created_at", .datetime, .required)
            .field("updated_at", .datetime, .required)
            .field("version", .int64, .required, .sql(.default(SQLLiteral.numeric("1"))))
            .field("removed_at", .datetime)
            .field("removed_by_issuer", .string)
            .field("removed_by_subject", .string)
            // The target of the composite reference from invitations.
            .unique(on: "id", "group_id")
            .constraint(.custom(SQLConstraint(algorithm: SQLTableConstraintAlgorithm.check(SQLRaw("""
                role IN ('admin', 'researcher')
                AND length(member_issuer) BETWEEN 1 AND 2048 AND length(member_subject) BETWEEN 1 AND 255
                AND updated_at >= created_at AND version > 0
                AND ((removed_at IS NULL AND removed_by_issuer IS NULL AND removed_by_subject IS NULL)
                    OR (removed_at >= created_at AND removed_by_issuer IS NOT NULL AND removed_by_subject IS NOT NULL
                        AND length(removed_by_issuer) BETWEEN 1 AND 2048 AND length(removed_by_subject) BETWEEN 1 AND 255))
                """)), name: SQLIdentifier("team_memberships_valid"))))
            .create()
        try await sql.raw("""
            CREATE UNIQUE INDEX team_memberships_active
            ON team_memberships (group_id, member_issuer, member_subject) WHERE removed_at IS NULL
            """)
            .run()
        try await sql.raw("""
            CREATE INDEX team_memberships_member ON team_memberships (member_issuer, member_subject) WHERE removed_at IS NULL
            """)
            .run()
        try await sql.raw("CREATE INDEX team_memberships_group ON team_memberships (group_id, created_at, id)").run()
    }

    private func createInvitations(on database: any Database, sql: any SQLDatabase) async throws {
        try await database.schema("team_invitations")
            .id()
            .field("group_id", .uuid, .required, .references("groups", "id", onDelete: .cascade))
            .field("identity_kind", .string, .required)
            .field("identity", .string, .required)
            .field("role", .string, .required)
            .field("created_by_issuer", .string, .required)
            .field("created_by_subject", .string, .required)
            .field("created_at", .datetime, .required)
            .field("expires_at", .datetime, .required)
            .field("revoked_at", .datetime)
            .field("revoked_by_issuer", .string)
            .field("revoked_by_subject", .string)
            .field("accepted_at", .datetime)
            .field("accepted_issuer", .string)
            .field("accepted_subject", .string)
            .field("membership_id", .uuid)
            // An accepted invitation refers to a membership of its own team. Deleting a team deletes both.
            .foreignKey(["membership_id", "group_id"], references: "team_memberships", ["id", "group_id"], onDelete: .cascade)
            .constraint(.custom(SQLConstraint(algorithm: SQLTableConstraintAlgorithm.check(SQLRaw("""
                identity_kind IN ('account', 'email') AND role IN ('admin', 'researcher')
                AND length(identity) BETWEEN 1 AND 320 AND expires_at > created_at
                AND length(created_by_issuer) BETWEEN 1 AND 2048 AND length(created_by_subject) BETWEEN 1 AND 255
                AND ((revoked_at IS NULL AND revoked_by_issuer IS NULL AND revoked_by_subject IS NULL)
                    OR (revoked_at >= created_at AND revoked_by_issuer IS NOT NULL AND revoked_by_subject IS NOT NULL
                        AND length(revoked_by_issuer) BETWEEN 1 AND 2048 AND length(revoked_by_subject) BETWEEN 1 AND 255))
                AND ((accepted_at IS NULL AND accepted_issuer IS NULL AND accepted_subject IS NULL AND membership_id IS NULL)
                    OR (accepted_at >= created_at AND accepted_at < expires_at AND membership_id IS NOT NULL
                        AND accepted_issuer IS NOT NULL AND accepted_subject IS NOT NULL
                        AND length(accepted_issuer) BETWEEN 1 AND 2048 AND length(accepted_subject) BETWEEN 1 AND 255))
                AND (revoked_at IS NULL OR accepted_at IS NULL)
                """)), name: SQLIdentifier("team_invitations_valid"))))
            .create()
        try await sql.raw("""
            CREATE INDEX team_invitations_pending
            ON team_invitations (identity_kind, identity) WHERE revoked_at IS NULL AND accepted_at IS NULL
            """)
            .run()
        try await sql.raw("CREATE INDEX team_invitations_group ON team_invitations (group_id, created_at, id)").run()
    }

    /// One row per provisioned initial team name, which keeps a renamed or deleted team from being created again.
    private func createInitialTeams(on database: any Database) async throws {
        try await database.schema("initial_teams")
            .field("name", .string, .identifier(auto: false))
            .field("provisioned_at", .datetime, .required)
            .constraint(.custom(SQLConstraint(algorithm: SQLTableConstraintAlgorithm.check(SQLRaw("""
                length(name) BETWEEN 1 AND 100
                """)), name: SQLIdentifier("initial_teams_valid"))))
            .create()
    }
}
