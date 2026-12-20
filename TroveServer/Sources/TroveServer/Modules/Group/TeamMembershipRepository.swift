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


/// A team membership, with the person as recorded at the member's last sign-in.
struct TeamMemberRecord: Sendable {
    /// Fields that the identity service did not release, or a member who has not signed in since, are nil.
    struct Person: Sendable {
        let displayName: String?
        let identity: String?
        let email: String?
    }

    let id: UUID
    let groupID: UUID
    let member: AuditActor
    let role: AuthContext.GroupRole
    let addedAt: Date
    let updatedAt: Date
    let version: Int64
    let removedAt: Date?
    /// The invitation whose acceptance added the membership.
    let invitationID: UUID?
    let person: Person
}


/// Reads and writes of team memberships in the lock order of `TeamRows`. Rows are never deleted, so audit targets stay
/// resolvable.
enum TeamMembershipRepository {
    private static let selection: SQLQueryString = """
        SELECT m.id, m.group_id, m.member_issuer, m.member_subject, m.role, m.created_at, m.updated_at, m.version, m.removed_at,
            p.display_name, p.identity, p.email,
            (SELECT i.id FROM team_invitations i WHERE i.group_id = m.group_id AND i.membership_id = m.id
                ORDER BY i.accepted_at, i.id LIMIT 1) AS invitation_id
        FROM team_memberships m
        LEFT JOIN researcher_identities p ON p.issuer = m.member_issuer AND p.subject = m.member_subject
        """

    /// Active memberships of the team after the cursor in the order they were added, with one more than `limit` to
    /// show whether another page follows.
    static func activePage(group: UUID, after: UUID?, limit: Int, on database: any Database) async throws -> [TeamMemberRecord] {
        let sql = try sqlDatabase(database)
        if let after, try await find(after, in: group, on: database) == nil {
            throw ServerError.badRequest("The cursor is not a membership of the team")
        }
        let cursor: SQLQueryString = if let after {
            """
            AND (m.created_at, m.id) > (
                SELECT c.created_at, c.id FROM team_memberships c WHERE c.id = \(bind: after) AND c.group_id = \(bind: group)
            )
            """
        } else {
            ""
        }
        return try await sql.raw("""
            \(selection)
            WHERE m.group_id = \(bind: group) AND m.removed_at IS NULL \(cursor)
            ORDER BY m.created_at, m.id LIMIT \(bind: limit + 1)
            """)
            .all()
            .map(record)
    }

    /// A membership of the team, active or removed, without a lock; nil when the team has no such membership.
    static func find(_ id: UUID, in group: UUID, on database: any Database) async throws -> TeamMemberRecord? {
        try await sqlDatabase(database).raw("\(selection) WHERE m.id = \(bind: id) AND m.group_id = \(bind: group)").first().map(record)
    }

    /// Locks a membership of the team, active or removed, after the team row; nil when the team has no such membership.
    static func lock(_ id: UUID, in group: UUID, on transaction: any Database) async throws -> TeamMemberRecord? {
        guard transaction.inTransaction else { throw AuditError.transactionRequired }
        let sql = try sqlDatabase(transaction)
        if sql.dialect.name != "sqlite" {
            // SQLite holds its writer lock since the team row lock.
            _ = try await sql.raw("SELECT id FROM team_memberships WHERE id = \(bind: id) AND group_id = \(bind: group) FOR UPDATE").first()
        }
        return try await find(id, in: group, on: transaction)
    }

    /// Locks the member's active membership in the team after the team row and the invitation rows; nil without one.
    static func lockActive(of member: AuditActor, in group: UUID, on transaction: any Database) async throws -> TeamMemberRecord? {
        guard transaction.inTransaction else { throw AuditError.transactionRequired }
        let sql = try sqlDatabase(transaction)
        let lock: SQLQueryString = sql.dialect.name == "sqlite" ? "" : "FOR UPDATE"
        let row = try await sql.raw("""
            SELECT id FROM team_memberships
            WHERE group_id = \(bind: group) AND member_issuer = \(bind: member.issuer) AND member_subject = \(bind: member.subject)
                AND removed_at IS NULL \(lock)
            """)
            .first()
        guard let row else {
            return nil
        }
        return try await find(row.decode(column: "id", as: UUID.self), in: group, on: transaction)
    }

    /// When the member's latest membership in the team was removed, if one was.
    static func latestRemoval(of member: AuditActor, in group: UUID, on database: any Database) async throws -> Date? {
        let row = try await sqlDatabase(database).raw("""
            SELECT MAX(removed_at) AS removed_at FROM team_memberships
            WHERE group_id = \(bind: group) AND member_issuer = \(bind: member.issuer) AND member_subject = \(bind: member.subject)
            """)
            .first()
        return try row?.decode(column: "removed_at", as: Date?.self)
    }

    /// Inserts an active membership at `now`.
    static func insert(
        _ member: AuditActor, role: AuthContext.GroupRole, in group: UUID, at now: Date, on transaction: any Database
    ) async throws -> TeamMemberRecord {
        guard transaction.inTransaction else { throw AuditError.transactionRequired }
        let id = UUID()
        try await sqlDatabase(transaction).raw("""
            INSERT INTO team_memberships (id, group_id, member_issuer, member_subject, role, created_at, updated_at)
            VALUES (\(bind: id), \(bind: group), \(bind: member.issuer), \(bind: member.subject), \(bind: role.rawValue),
                \(bind: now), \(bind: now))
            """)
            .run()
        guard let created = try await find(id, in: group, on: transaction) else { throw ServerError.unexpectedError }
        return created
    }

    /// The number of active administrators of the team other than the given membership. Call under the team row lock.
    static func otherActiveAdministrators(in group: UUID, besides id: UUID, on transaction: any Database) async throws -> Int {
        let row = try await sqlDatabase(transaction).raw("""
            SELECT COUNT(*) AS administrators FROM team_memberships
            WHERE group_id = \(bind: group) AND role = 'admin' AND removed_at IS NULL AND id <> \(bind: id)
            """)
            .first()
        return try row?.decode(column: "administrators", as: Int.self) ?? 0
    }

    /// Sets the role of an active membership. The update time comes from the database's clock.
    static func setRole(_ role: AuthContext.GroupRole, of member: TeamMemberRecord, on transaction: any Database) async throws -> TeamMemberRecord {
        let sql = try sqlDatabase(transaction)
        try await sql.raw("""
            UPDATE team_memberships SET role = \(bind: role.rawValue), version = version + 1, updated_at = \(TeamRows.now(notBefore: "updated_at", on: sql))
            WHERE id = \(bind: member.id) AND removed_at IS NULL
            """)
            .run()
        guard let updated = try await find(member.id, in: member.groupID, on: transaction), updated.role == role else {
            throw ServerError.unexpectedError
        }
        return updated
    }

    /// Removes an active membership. The removal time comes from the database's clock.
    static func remove(_ member: TeamMemberRecord, by actor: AuditActor, on transaction: any Database) async throws -> TeamMemberRecord {
        let sql = try sqlDatabase(transaction)
        try await sql.raw("""
            UPDATE team_memberships SET version = version + 1, removed_at = \(TeamRows.now(notBefore: "updated_at", on: sql)),
                removed_by_issuer = \(bind: actor.issuer), removed_by_subject = \(bind: actor.subject)
            WHERE id = \(bind: member.id) AND removed_at IS NULL
            """)
            .run()
        guard let removed = try await find(member.id, in: member.groupID, on: transaction), removed.removedAt != nil else {
            throw ServerError.unexpectedError
        }
        return removed
    }

    /// The same pending invitations that removal or demotion would revoke. The team row protects enumeration.
    static func restrictionInvitations(
        of member: AuditActor, in group: UUID, includeRecipient: Bool, on database: any Database
    ) async throws -> [UUID] {
        let sql = try sqlDatabase(database)
        let recipient: SQLQueryString = includeRecipient ? """
            OR EXISTS (
                SELECT 1 FROM researcher_identities p WHERE p.identity_kind = i.identity_kind AND p.identity = i.identity
                    AND p.issuer = \(bind: member.issuer) AND p.subject = \(bind: member.subject)
            )
            """ : ""
        return try await sql.raw("""
            SELECT i.id FROM team_invitations i
            WHERE i.group_id = \(bind: group) AND i.revoked_at IS NULL AND i.accepted_at IS NULL
                AND i.expires_at > \(TeamRows.now(on: sql))
                AND ((i.created_by_issuer = \(bind: member.issuer) AND i.created_by_subject = \(bind: member.subject)) \(recipient))
            ORDER BY i.id LIMIT \(bind: RecoveryMembershipOperation.maximumRevocations + 1)
            """)
            .all(decodingColumn: "id", as: UUID.self)
    }

    /// Locks and revokes the team's pending, unexpired invitations for the identity that the member was recorded with at
    /// sign-in, and returns their IDs. Call after the team row lock and before the membership lock.
    static func revokePendingInvitations(
        of member: AuditActor, in group: UUID, by actor: AuditActor, on transaction: any Database
    ) async throws -> [UUID] {
        guard transaction.inTransaction else { throw AuditError.transactionRequired }
        let sql = try sqlDatabase(transaction)
        let lock: SQLQueryString = sql.dialect.name == "sqlite" ? "" : "FOR UPDATE OF i"
        let invitations = try await sql.raw("""
            SELECT i.id FROM team_invitations i
            JOIN researcher_identities p ON p.identity_kind = i.identity_kind AND p.identity = i.identity
            WHERE i.group_id = \(bind: group) AND i.revoked_at IS NULL AND i.accepted_at IS NULL AND i.expires_at > \(TeamRows.now(on: sql))
                AND p.issuer = \(bind: member.issuer) AND p.subject = \(bind: member.subject)
            ORDER BY i.id \(lock)
            """)
            .all(decodingColumn: "id", as: UUID.self)
        for invitation in invitations {
            try await sql.raw("""
                UPDATE team_invitations SET revoked_at = \(TeamRows.now(notBefore: "created_at", on: sql)),
                    revoked_by_issuer = \(bind: actor.issuer), revoked_by_subject = \(bind: actor.subject)
                WHERE id = \(bind: invitation) AND revoked_at IS NULL AND accepted_at IS NULL
                """)
                .run()
        }
        return invitations
    }

    /// Locks and revokes the team's pending, unexpired invitations that the member created, and returns their IDs. A
    /// removal or a demotion from administrator ends the member's authority to invite, so an invitation from before it
    /// does not let a colleague join later. Call after the team row lock.
    static func revokeInvitations(
        createdBy member: AuditActor, in group: UUID, by actor: AuditActor, on transaction: any Database
    ) async throws -> [UUID] {
        guard transaction.inTransaction else { throw AuditError.transactionRequired }
        let sql = try sqlDatabase(transaction)
        let lock: SQLQueryString = sql.dialect.name == "sqlite" ? "" : "FOR UPDATE"
        let invitations = try await sql.raw("""
            SELECT id FROM team_invitations
            WHERE group_id = \(bind: group) AND revoked_at IS NULL AND accepted_at IS NULL AND expires_at > \(TeamRows.now(on: sql))
                AND created_by_issuer = \(bind: member.issuer) AND created_by_subject = \(bind: member.subject)
            ORDER BY id \(lock)
            """)
            .all(decodingColumn: "id", as: UUID.self)
        for invitation in invitations {
            try await sql.raw("""
                UPDATE team_invitations SET revoked_at = \(TeamRows.now(notBefore: "created_at", on: sql)),
                    revoked_by_issuer = \(bind: actor.issuer), revoked_by_subject = \(bind: actor.subject)
                WHERE id = \(bind: invitation) AND revoked_at IS NULL AND accepted_at IS NULL
                """)
                .run()
        }
        return invitations
    }

    private static func sqlDatabase(_ database: any Database) throws -> any SQLDatabase {
        guard let sql = database as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
        return sql
    }

    private static func record(_ row: any SQLRow) throws -> TeamMemberRecord {
        guard let role = AuthContext.GroupRole(rawValue: try row.decode(column: "role", as: String.self)) else {
            throw ServerError.unexpectedError
        }
        return .init(
            id: try row.decode(column: "id", as: UUID.self),
            groupID: try row.decode(column: "group_id", as: UUID.self),
            member: .init(
                issuer: try row.decode(column: "member_issuer", as: String.self),
                subject: try row.decode(column: "member_subject", as: String.self)
            ),
            role: role,
            addedAt: try row.decode(column: "created_at", as: Date.self),
            updatedAt: try row.decode(column: "updated_at", as: Date.self),
            version: try row.decode(column: "version", as: Int64.self),
            removedAt: try row.decode(column: "removed_at", as: Date?.self),
            invitationID: try row.decode(column: "invitation_id", as: UUID?.self),
            person: .init(
                displayName: try row.decode(column: "display_name", as: String?.self),
                identity: try row.decode(column: "identity", as: String?.self),
                email: try row.decode(column: "email", as: String?.self)
            )
        )
    }
}
