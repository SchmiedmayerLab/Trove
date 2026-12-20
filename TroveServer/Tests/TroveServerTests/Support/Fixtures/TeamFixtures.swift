//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Fluent
import Foundation
import JWTKit
import SQLKit
@testable import TroveServer


/// Team memberships and study grants written from group paths such as `/<team>/admin`, `/<team>/researcher`,
/// `/<team>/data-reader`, `/<team>/data-exporter`, `/<team>/audit-reader`, `/<team>/study-editor` and
/// `/<team>/principal-investigator`.
///
/// A test states what a researcher may do with the group paths of its token. Signing a researcher token with group
/// paths, or calling `assign(_:to:issuer:)`, adds them to that identity: its memberships and grants are written on the
/// teams and studies that exist and on those the group and study fixtures create later. An identity holds the paths
/// of all tokens signed for it; the highest role path of a team decides its role. `synchronize` replaces an identity's
/// paths on the teams and studies that exist.
enum TeamFixtures {
    /// The group paths assigned to each identity in the current test application.
    final class TokenPaths: @unchecked Sendable {
        let database: any Database
        private let lock = NSLock()
        private var paths: [Identity: [String]] = [:]

        var assignments: [Identity: [String]] {
            lock.withLock { paths }
        }

        init(database: any Database) {
            self.database = database
        }

        func assign(_ groups: [String], to identity: Identity) async throws {
            let combined = lock.withLock {
                paths[identity, default: []].append(contentsOf: groups)
                return paths[identity] ?? []
            }
            try await TeamFixtures.grant(combined, on: database, to: identity.subject, issuer: identity.issuer)
        }
    }

    struct Identity: Hashable, Sendable {
        let issuer: String
        let subject: String
    }

    /// The subject of `TestApp.Token.researcher`.
    static let researcherSubject = "researcher-test-user"

    /// The group paths of the identities in the current test application.
    @TaskLocal static var tokens: TokenPaths?

    private static let registry = NSLock()
    /// Each entry retains its keys, so that no later key collection reuses the identifier of a registered one.
    nonisolated(unsafe) private static var applications: [ObjectIdentifier: (keys: JWTKeyCollection, tokens: TokenPaths)] = [:]

    /// Associates a test application's paths with the keys that sign its tokens, for tests that configure an
    /// application without `TestApp.withApp`.
    static func register(_ tokens: TokenPaths, for keys: JWTKeyCollection) {
        registry.withLock { applications[ObjectIdentifier(keys)] = (keys, tokens) }
    }

    static func registered(for keys: JWTKeyCollection) -> TokenPaths? {
        registry.withLock { applications[ObjectIdentifier(keys)]?.tokens }
    }

    /// Adds group paths to an identity of the current test application, also for teams and studies created later.
    static func assign(_ paths: [String], to subject: String, issuer: String = TestApp.researcherIssuer) async throws {
        guard let tokens else {
            preconditionFailure("TeamFixtures.assign needs the application of TestApp.withApp")
        }
        try await tokens.assign(paths, to: .init(issuer: issuer, subject: subject))
    }

    private static func paths(of team: String, in groups: [String]) -> Set<String> {
        Set(groups.compactMap { path in
            guard path.hasPrefix("/") else {
                return nil
            }
            let parts = path.dropFirst().split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
            return parts.count == 2 && parts[0] == team ? String(parts[1]) : nil
        })
    }

    static func recordMembership(group: Group, on database: any Database) async throws {
        for (identity, paths) in tokens?.assignments ?? [:] {
            try await writeMembership(group: group, paths: paths, member: identity, on: database)
        }
    }

    static func recordGrants(study: Study, on database: any Database) async throws {
        guard let assignments = tokens?.assignments, !assignments.isEmpty,
              let group = try await Group.find(study.$group.id, on: database) else {
            return
        }
        for (identity, paths) in assignments {
            try await writeGrants(study: study, group: group, paths: paths, member: identity, on: database)
        }
    }

    /// Writes the memberships and study grants that the paths name, on the teams and studies that exist.
    static func grant(
        _ paths: [String],
        on database: any Database,
        to subject: String = researcherSubject,
        issuer: String = TestApp.researcherIssuer
    ) async throws {
        let member = Identity(issuer: issuer, subject: subject)
        for group in try await Group.query(on: database).all() {
            try await writeMembership(group: group, paths: paths, member: member, on: database)
            for study in try await Study.query(on: database).filter(\.$group.$id == group.requireId()).all() {
                try await writeGrants(study: study, group: group, paths: paths, member: member, on: database)
            }
        }
    }

    /// Makes the identity's memberships and grants match the paths on the teams and studies that exist.
    static func synchronize(
        subject: String,
        paths: [String],
        on database: any Database,
        issuer: String = TestApp.researcherIssuer
    ) async throws {
        guard let sql = database as? any SQLDatabase else {
            return
        }
        let member = Identity(issuer: issuer, subject: subject)
        for group in try await Group.query(on: database).all() {
            let groupID = try group.requireId()
            if role(in: Self.paths(of: group.name, in: paths)) == nil {
                try await removeMembership(from: groupID, on: database, of: subject, issuer: issuer)
                continue
            }
            try await writeMembership(group: group, paths: paths, member: member, on: database, exact: true)
            let named = Self.paths(of: group.name, in: paths)
            for study in try await Study.query(on: database).filter(\.$group.$id == groupID).all() {
                let unwanted = AuthContext.StudyGrant.allCases.filter { !named.contains($0.rawValue) }.map(\.rawValue)
                if !unwanted.isEmpty {
                    try await sql.raw("""
                        UPDATE study_grants SET revoked_at = \(bind: Date()), revoked_by_issuer = \(bind: TestApp.researcherIssuer),
                            revoked_by_subject = 'test-fixture'
                        WHERE study_id = \(bind: study.requireId()) AND revoked_at IS NULL AND kind IN (\(binds: unwanted))
                            AND membership_id IN (SELECT id FROM team_memberships WHERE member_issuer = \(bind: issuer)
                                AND member_subject = \(bind: subject) AND removed_at IS NULL)
                        """)
                        .run()
                }
                try await writeGrants(study: study, group: group, paths: paths, member: member, on: database)
            }
        }
    }

    /// Removes the identity's active membership in a team and revokes its study grants there, as a removal does.
    static func removeMembership(
        from group: UUID,
        on database: any Database,
        of subject: String = researcherSubject,
        issuer: String = TestApp.researcherIssuer
    ) async throws {
        guard let sql = database as? any SQLDatabase else {
            return
        }
        let now = Date()
        try await sql.raw("""
            UPDATE study_grants SET revoked_at = \(bind: now), revoked_by_issuer = \(bind: TestApp.researcherIssuer),
                revoked_by_subject = 'test-fixture'
            WHERE revoked_at IS NULL AND membership_id IN (SELECT id FROM team_memberships WHERE group_id = \(bind: group)
                AND member_issuer = \(bind: issuer) AND member_subject = \(bind: subject) AND removed_at IS NULL)
            """)
            .run()
        try await sql.raw("""
            UPDATE team_memberships SET version = version + 1, removed_at = \(bind: Date()), removed_by_issuer = \(bind: TestApp.researcherIssuer),
                removed_by_subject = 'test-fixture'
            WHERE group_id = \(bind: group) AND member_issuer = \(bind: issuer) AND member_subject = \(bind: subject)
                AND removed_at IS NULL
            """)
            .run()
    }

    /// Changes the role of the identity's active membership in a team.
    static func changeRole(
        in group: UUID,
        to role: AuthContext.GroupRole,
        on database: any Database,
        of subject: String = researcherSubject,
        issuer: String = TestApp.researcherIssuer
    ) async throws {
        guard let sql = database as? any SQLDatabase else {
            return
        }
        try await sql.raw("""
            UPDATE team_memberships SET version = version + 1, role = \(bind: role.rawValue), updated_at = \(bind: Date())
            WHERE group_id = \(bind: group) AND member_issuer = \(bind: issuer) AND member_subject = \(bind: subject)
                AND removed_at IS NULL
            """)
            .run()
    }

    private static func role(in named: Set<String>) -> AuthContext.GroupRole? {
        named.contains("admin") ? .admin : named.contains("researcher") ? .researcher : nil
    }

    private static func activeMembership(group: UUID, member: Identity, sql: any SQLDatabase) async throws -> (id: UUID, role: String)? {
        let row = try await sql.raw("""
            SELECT id, role FROM team_memberships
            WHERE group_id = \(bind: group) AND member_issuer = \(bind: member.issuer) AND member_subject = \(bind: member.subject)
                AND removed_at IS NULL
            """)
            .first()
        return try row.map { try ($0.decode(column: "id", as: UUID.self), $0.decode(column: "role", as: String.self)) }
    }

    /// Writes the role that the paths name. An existing membership keeps a higher role unless `exact` is set.
    private static func writeMembership(
        group: Group,
        paths: [String],
        member: Identity,
        on database: any Database,
        exact: Bool = false
    ) async throws {
        guard let role = role(in: Self.paths(of: group.name, in: paths)), let sql = database as? any SQLDatabase else {
            return
        }
        let groupID = try group.requireId()
        if let active = try await activeMembership(group: groupID, member: member, sql: sql) {
            let current = AuthContext.GroupRole(rawValue: active.role) ?? .researcher
            let target = exact ? role : max(current, role)
            if target != current {
                try await changeRole(in: groupID, to: target, on: database, of: member.subject, issuer: member.issuer)
            }
            return
        }
        let now = Date()
        try await sql.raw("""
            INSERT INTO team_memberships (id, group_id, member_issuer, member_subject, role, created_at, updated_at)
            VALUES (\(bind: UUID()), \(bind: groupID), \(bind: member.issuer), \(bind: member.subject),
                \(bind: role.rawValue), \(bind: now), \(bind: now))
            """)
            .run()
    }

    private static func writeGrants(study: Study, group: Group, paths: [String], member: Identity, on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase,
              let membership = try await activeMembership(group: group.requireId(), member: member, sql: sql)?.id else {
            return
        }
        let named = Self.paths(of: group.name, in: paths)
        for grant in AuthContext.StudyGrant.allCases where named.contains(grant.rawValue) {
            let existing = try await sql.raw("""
                SELECT id FROM study_grants
                WHERE study_id = \(bind: study.requireId()) AND membership_id = \(bind: membership) AND kind = \(bind: grant.rawValue)
                    AND revoked_at IS NULL
                """)
                .first()
            guard existing == nil else { continue }
            try await sql.raw("""
                INSERT INTO study_grants (id, study_id, group_id, membership_id, kind, granted_at, granted_by_issuer, granted_by_subject)
                VALUES (\(bind: UUID()), \(bind: study.requireId()), \(bind: group.requireId()), \(bind: membership),
                    \(bind: grant.rawValue), \(bind: Date()), \(bind: TestApp.researcherIssuer), 'test-fixture')
                """)
                .run()
        }
    }
}
