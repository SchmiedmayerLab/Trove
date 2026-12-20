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


/// Reads the team roles and study grants that Trove stores for a researcher.
/// Checks that guard an effect read on the transaction of that effect.
enum TeamAuthority {
    struct Membership: Sendable {
        let id: UUID
        let role: AuthContext.GroupRole
        let since: Date
    }

    /// The SQL database of a read. A read on an effect's PostgreSQL transaction requires read committed, so that a
    /// removal, demotion or revocation that committed while the transaction waited for a lock is seen.
    private static func sqlDatabase(_ database: any Database) async throws -> any SQLDatabase {
        guard let sql = database as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
        try await TeamRows.requireReadCommittedRecheck(on: database)
        return sql
    }

    /// The roles of the researcher's active memberships, keyed by team ID.
    static func roles(of member: AuditActor, on database: any Database) async throws -> [UUID: AuthContext.GroupRole] {
        let sql = try await sqlDatabase(database)
        let rows = try await sql.raw("""
            SELECT group_id, role FROM team_memberships
            WHERE member_issuer = \(bind: member.issuer) AND member_subject = \(bind: member.subject) AND removed_at IS NULL
            """)
            .all()
        var roles: [UUID: AuthContext.GroupRole] = [:]
        for row in rows {
            guard let role = AuthContext.GroupRole(rawValue: try row.decode(column: "role", as: String.self)) else {
                throw ServerError.unexpectedError
            }
            roles[try row.decode(column: "group_id", as: UUID.self)] = role
        }
        return roles
    }

    /// Whether the researcher has an active membership in any team.
    static func isMember(_ member: AuditActor, on database: any Database) async throws -> Bool {
        let sql = try await sqlDatabase(database)
        let membership = try await sql.raw("""
            SELECT 1 AS member FROM team_memberships
            WHERE member_issuer = \(bind: member.issuer) AND member_subject = \(bind: member.subject) AND removed_at IS NULL
            LIMIT 1
            """)
            .first()
        return membership != nil
    }

    /// The researcher's role in one team, or nil without an active membership.
    static func role(of member: AuditActor, in group: UUID, on database: any Database) async throws -> AuthContext.GroupRole? {
        try await membership(of: member, in: group, on: database)?.role
    }

    /// The researcher's active membership in one team: its role and when it began.
    static func membership(
        of member: AuditActor,
        in group: UUID,
        on database: any Database
    ) async throws -> Membership? {
        let sql = try await sqlDatabase(database)
        let row = try await sql.raw("""
            SELECT id, role, created_at FROM team_memberships
            WHERE group_id = \(bind: group) AND member_issuer = \(bind: member.issuer) AND member_subject = \(bind: member.subject)
                AND removed_at IS NULL
            """)
            .first()
        return try row.map { row in
            guard let role = AuthContext.GroupRole(rawValue: try row.decode(column: "role", as: String.self)) else {
                throw ServerError.unexpectedError
            }
            return try .init(id: row.decode(column: "id", as: UUID.self), role: role, since: row.decode(column: "created_at", as: Date.self))
        }
    }

    /// The researcher's active grants on the studies of one team, or on one of its studies, keyed by study ID.
    /// A grant counts only while the membership it names is active.
    static func studyGrants(
        of member: AuditActor,
        group: UUID,
        study: UUID?,
        on database: any Database
    ) async throws -> [UUID: Set<AuthContext.StudyGrant>] {
        let sql = try await sqlDatabase(database)
        let studyFilter: SQLQueryString = study.map { "AND g.study_id = \(bind: $0)" } ?? ""
        let rows = try await sql.raw("""
            SELECT g.study_id, g.kind FROM study_grants g
            JOIN team_memberships m ON m.id = g.membership_id AND m.group_id = g.group_id
            WHERE g.group_id = \(bind: group) \(studyFilter) AND g.revoked_at IS NULL AND m.removed_at IS NULL
                AND m.member_issuer = \(bind: member.issuer) AND m.member_subject = \(bind: member.subject)
            """)
            .all()
        var grants: [UUID: Set<AuthContext.StudyGrant>] = [:]
        for row in rows {
            guard let grant = AuthContext.StudyGrant(rawValue: try row.decode(column: "kind", as: String.self)) else {
                throw ServerError.unexpectedError
            }
            grants[try row.decode(column: "study_id", as: UUID.self), default: []].insert(grant)
        }
        return grants
    }

    /// The researcher's active grants on one study.
    static func studyGrants(of member: AuditActor, study: Study, on database: any Database) async throws -> Set<AuthContext.StudyGrant> {
        let id = try study.requireId()
        return try await studyGrants(of: member, group: study.$group.id, study: id, on: database)[id] ?? []
    }

    /// Whether the researcher holds at least one of `kinds` on the study.
    static func holdsStudyGrant(
        of member: AuditActor, among kinds: Set<AuthContext.StudyGrant>, study: Study, on database: any Database
    ) async throws -> Bool {
        try await RecoveryStudyGrantRestriction.requireAvailable(study.requireID(), on: database)
        let grants = try await studyGrants(of: member, study: study, on: database)
        return !grants.isDisjoint(with: kinds)
    }
}
