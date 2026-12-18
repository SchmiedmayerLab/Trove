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


/// A team invitation: an identity, a team and a role, until it is accepted, revoked or expires.
struct TeamInvitationRecord: Sendable {
    enum State: String, Sendable {
        case pending
        case accepted
        case revoked
        case expired
    }

    let id: UUID
    let groupID: UUID
    let kind: TeamInvitationSettings.Kind
    let identity: String
    let role: AuthContext.GroupRole
    let createdBy: AuditActor
    let createdAt: Date
    let expiresAt: Date
    let revokedAt: Date?
    let acceptedAt: Date?
    /// The inviter as recorded at their last sign-in, if recorded.
    let inviter: ResearcherIdentityRepository.Person?
    /// The database's time when the row was read.
    let observedAt: Date

    /// The state at the time the row was read.
    var state: State {
        state(at: observedAt)
    }

    func state(at now: Date) -> State {
        if acceptedAt != nil {
            return .accepted
        }
        if revokedAt != nil {
            return .revoked
        }
        return expiresAt > now ? .pending : .expired
    }
}


/// Reads and writes of team invitations in the lock order of `TeamRows`. Rows are never deleted, so audit targets stay
/// resolvable.
enum TeamInvitationRepository {
    /// What an administrator asks to invite.
    struct Request: Sendable {
        let identity: String
        let kind: TeamInvitationSettings.Kind
        let role: AuthContext.GroupRole
        let group: UUID
        let createdAt: Date
        let expiresAt: Date
    }

    /// The columns of an invitation with the database's time of the read, which decides its state and the pending filter
    /// of a page. The time is a common table expression, so PostgreSQL reads the clock once per statement.
    private static func selection(_ sql: any SQLDatabase) -> SQLQueryString {
        """
        WITH t AS (SELECT \(TeamRows.now(on: sql)) AS observed_at)
        SELECT t.observed_at, i.id, i.group_id, i.identity_kind, i.identity, i.role,
            i.created_by_issuer, i.created_by_subject, i.created_at, i.expires_at, i.revoked_at, i.accepted_at,
            p.display_name AS inviter_name, p.identity AS inviter_identity, p.email AS inviter_email
        FROM t
        CROSS JOIN team_invitations i
        LEFT JOIN researcher_identities p ON p.issuer = i.created_by_issuer AND p.subject = i.created_by_subject
        """
    }

    /// The team's invitations before the cursor, newest first, with one more than `limit` to show whether another page
    /// follows. With `pendingOnly`, only invitations pending by the database's clock.
    static func page(group: UUID, pendingOnly: Bool, before: UUID?, limit: Int, on database: any Database) async throws -> [TeamInvitationRecord] {
        let sql = try sqlDatabase(database)
        if let before, try await find(before, in: group, on: database) == nil {
            throw ServerError.badRequest("The cursor is not an invitation of the team")
        }
        let cursor: SQLQueryString = if let before {
            """
            AND (i.created_at, i.id) < (
                SELECT c.created_at, c.id FROM team_invitations c WHERE c.id = \(bind: before) AND c.group_id = \(bind: group)
            )
            """
        } else {
            ""
        }
        let pending: SQLQueryString = pendingOnly ? "AND i.revoked_at IS NULL AND i.accepted_at IS NULL AND i.expires_at > t.observed_at" : ""
        return try await sql.raw("""
            \(selection(sql)) WHERE i.group_id = \(bind: group) \(pending) \(cursor)
            ORDER BY i.created_at DESC, i.id DESC LIMIT \(bind: limit + 1)
            """)
            .all()
            .map(record)
    }

    /// An invitation of the team without a lock.
    static func find(_ id: UUID, in group: UUID, on database: any Database) async throws -> TeamInvitationRecord? {
        let sql = try sqlDatabase(database)
        return try await sql.raw("\(selection(sql)) WHERE i.id = \(bind: id) AND i.group_id = \(bind: group)").first().map(record)
    }

    /// Locks an invitation of the team after the team row; nil when the team has no such invitation.
    static func lock(_ id: UUID, in group: UUID, on transaction: any Database) async throws -> TeamInvitationRecord? {
        let sql = try lockingDatabase(transaction)
        if sql.dialect.name != "sqlite" {
            _ = try await sql.raw("SELECT id FROM team_invitations WHERE id = \(bind: id) AND group_id = \(bind: group) FOR UPDATE").first()
        }
        return try await find(id, in: group, on: transaction)
    }

    /// The team's invitation for the identity that is pending at `now`, if any. Call under the team row lock.
    static func pending(
        _ identity: String, kind: TeamInvitationSettings.Kind, in group: UUID, at now: Date, on transaction: any Database
    ) async throws -> TeamInvitationRecord? {
        let sql = try lockingDatabase(transaction)
        return try await sql.raw("""
            \(selection(sql)) WHERE i.group_id = \(bind: group) AND i.identity_kind = \(bind: kind.rawValue) AND i.identity = \(bind: identity)
                AND i.revoked_at IS NULL AND i.accepted_at IS NULL AND i.expires_at > \(bind: now)
            ORDER BY i.created_at, i.id LIMIT 1
            """)
            .first()
            .map(record)
    }

    /// The IDs and teams of up to 100 invitations for the identity that are pending by the database's clock and that
    /// another person created, without locks.
    static func pendingForIdentity(
        _ identity: String, kind: TeamInvitationSettings.Kind, excludingCreator creator: AuditActor, on database: any Database
    ) async throws -> [(id: UUID, group: UUID)] {
        let sql = try sqlDatabase(database)
        return try await sql.raw("""
            SELECT id, group_id FROM team_invitations
            WHERE identity_kind = \(bind: kind.rawValue) AND identity = \(bind: identity)
                AND revoked_at IS NULL AND accepted_at IS NULL AND expires_at > \(TeamRows.now(on: sql))
                AND NOT (created_by_issuer = \(bind: creator.issuer) AND created_by_subject = \(bind: creator.subject))
            ORDER BY group_id, created_at, id LIMIT 100
            """)
            .all()
            .map { (try $0.decode(column: "id", as: UUID.self), try $0.decode(column: "group_id", as: UUID.self)) }
    }

    /// Inserts a pending invitation.
    static func insert(_ request: Request, by actor: AuditActor, on transaction: any Database) async throws -> TeamInvitationRecord {
        let sql = try lockingDatabase(transaction)
        let id = UUID()
        let (identity, kind, role, group, expiresAt) = (request.identity, request.kind, request.role, request.group, request.expiresAt)
        try await sql.raw("""
            INSERT INTO team_invitations (id, group_id, identity_kind, identity, role, created_by_issuer, created_by_subject,
                created_at, expires_at)
            VALUES (\(bind: id), \(bind: group), \(bind: kind.rawValue), \(bind: identity), \(bind: role.rawValue),
                \(bind: actor.issuer), \(bind: actor.subject), \(bind: request.createdAt), \(bind: expiresAt))
            """)
            .run()
        guard let invitation = try await find(id, in: group, on: transaction) else { throw ServerError.unexpectedError }
        return invitation
    }

    /// Revokes a pending invitation. The revocation time comes from the database's clock.
    static func revoke(_ invitation: TeamInvitationRecord, by actor: AuditActor, on transaction: any Database) async throws -> TeamInvitationRecord {
        let sql = try lockingDatabase(transaction)
        try await sql.raw("""
            UPDATE team_invitations SET revoked_at = \(TeamRows.now(notBefore: "created_at", on: sql)),
                revoked_by_issuer = \(bind: actor.issuer), revoked_by_subject = \(bind: actor.subject)
            WHERE id = \(bind: invitation.id) AND revoked_at IS NULL AND accepted_at IS NULL
            """)
            .run()
        guard let revoked = try await find(invitation.id, in: invitation.groupID, on: transaction), revoked.revokedAt != nil else {
            throw ServerError.unexpectedError
        }
        return revoked
    }

    /// Marks a pending invitation accepted at `now` by the caller, with the membership it granted.
    static func accept(
        _ invitation: TeamInvitationRecord, membership: UUID, by actor: AuditActor, at now: Date, on transaction: any Database
    ) async throws {
        let changed = try await lockingDatabase(transaction).raw("""
            UPDATE team_invitations SET accepted_at = \(bind: now), accepted_issuer = \(bind: actor.issuer),
                accepted_subject = \(bind: actor.subject), membership_id = \(bind: membership)
            WHERE id = \(bind: invitation.id) AND revoked_at IS NULL AND accepted_at IS NULL
            RETURNING id
            """)
            .all()
        guard changed.count == 1 else { throw ServerError.unexpectedError }
    }

    private static func sqlDatabase(_ database: any Database) throws -> any SQLDatabase {
        guard let sql = database as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
        return sql
    }

    private static func lockingDatabase(_ transaction: any Database) throws -> any SQLDatabase {
        guard transaction.inTransaction else { throw AuditError.transactionRequired }
        return try sqlDatabase(transaction)
    }

    private static func record(_ row: any SQLRow) throws -> TeamInvitationRecord {
        guard let kind = TeamInvitationSettings.Kind(rawValue: try row.decode(column: "identity_kind", as: String.self)),
              let role = AuthContext.GroupRole(rawValue: try row.decode(column: "role", as: String.self)) else {
            throw ServerError.unexpectedError
        }
        let inviter = try row.decode(column: "inviter_identity", as: String?.self).map { identity in
            ResearcherIdentityRepository.Person(
                displayName: try row.decode(column: "inviter_name", as: String?.self),
                identity: identity,
                email: try row.decode(column: "inviter_email", as: String?.self)
            )
        }
        return .init(
            id: try row.decode(column: "id", as: UUID.self),
            groupID: try row.decode(column: "group_id", as: UUID.self),
            kind: kind,
            identity: try row.decode(column: "identity", as: String.self),
            role: role,
            createdBy: .init(
                issuer: try row.decode(column: "created_by_issuer", as: String.self),
                subject: try row.decode(column: "created_by_subject", as: String.self)
            ),
            createdAt: try row.decode(column: "created_at", as: Date.self),
            expiresAt: try row.decode(column: "expires_at", as: Date.self),
            revokedAt: try row.decode(column: "revoked_at", as: Date?.self),
            acceptedAt: try row.decode(column: "accepted_at", as: Date?.self),
            inviter: inviter,
            observedAt: try row.decode(column: "observed_at", as: Date.self)
        )
    }
}
