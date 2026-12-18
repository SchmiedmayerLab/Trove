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


/// Grants a team membership, and optionally study access, without an administrator's request.
/// Only the development seed command uses it. Each change is audited in its transaction.
struct TeamMembershipSeed: Sendable {
    struct Outcome: Equatable, Sendable {
        enum Membership: Equatable, Sendable {
            case added
            /// The member has an active membership, whose role stays as it is.
            case existing
            /// The member's latest membership was removed; the seed does not add the member again.
            case removed
        }

        var teamCreated = false
        var membership = Membership.existing
        var grantsAdded: [AuthContext.StudyGrant] = []
    }

    private struct Grantee {
        let group: UUID
        let membership: UUID
    }

    let database: any Database
    let auditContext: AuditEvent.Context

    /// Creates the team when no team has this name, under the name rules of `TeamSettings`, adds a membership with the role
    /// when the member never had one, and adds the study grants that an active membership lacks. It changes no role and
    /// does not add a removed member again.
    func seed(
        team name: String,
        member: AuditActor,
        role: AuthContext.GroupRole,
        study: UUID? = nil,
        grants: Set<AuthContext.StudyGrant> = []
    ) async throws -> Outcome {
        guard study != nil || grants.isEmpty else { throw ServerError.badRequest("Study grants require a study") }
        let name = try TeamSettings.name(name)
        return try await database.transaction { transaction in
            guard let sql = transaction as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
            try await TeamRows.useReadCommitted(on: transaction)
            var outcome = Outcome()
            let now = Date()
            let group: UUID
            // swiftlint:disable:next first_where - Fluent query builder, not a Sequence
            if let existing = try await Group.query(on: transaction).filter(\.$name == name).first() {
                group = try existing.requireId()
            } else {
                try await GroupRepository.lockNames(on: transaction)
                try await GroupRepository.requireAvailable(name: name, on: transaction)
                let created = Group(name: name, icon: TeamSettings.defaultIcon)
                try await created.create(on: transaction)
                group = try created.requireId()
                outcome.teamCreated = true
                try await record(.teamCreated, scope: .group(groupID: group), target: group, on: transaction)
            }
            // Like every writer, lock the team row, then the study row, before reading or changing memberships and grants.
            guard try await TeamRows.lock(group, on: transaction) != nil else { throw ServerError.unexpectedError }
            if let study {
                try await TeamRows.lockStudy(study, on: transaction)
            }
            let membership: UUID?
            (membership, outcome.membership) = try await grantMembership(group: group, member: member, role: role, now: now, sql: sql)
            guard let membership else {
                return outcome
            }
            if outcome.membership == .added {
                try await record(.teamMemberAdded, scope: .group(groupID: group), target: membership, on: transaction, version: role.rawValue)
            }
            if let study {
                let member = Grantee(group: group, membership: membership)
                outcome.grantsAdded = try await grantStudyAccess(study: study, to: member, grants: grants, now: now, on: transaction)
            }
            return outcome
        }
    }

    private func grantMembership(
        group: UUID, member: AuditActor, role: AuthContext.GroupRole, now: Date, sql: any SQLDatabase
    ) async throws -> (UUID?, Outcome.Membership) {
        let latest = try await sql.raw("""
            SELECT id, removed_at FROM team_memberships
            WHERE group_id = \(bind: group) AND member_issuer = \(bind: member.issuer) AND member_subject = \(bind: member.subject)
            ORDER BY removed_at IS NULL DESC, created_at DESC
            LIMIT 1
            """)
            .first()
        if let latest {
            guard try latest.decode(column: "removed_at", as: Date?.self) == nil else {
                return (nil, .removed)
            }
            return (try latest.decode(column: "id", as: UUID.self), .existing)
        }
        let id = UUID()
        try await sql.raw("""
            INSERT INTO team_memberships (id, group_id, member_issuer, member_subject, role, created_at, updated_at)
            VALUES (\(bind: id), \(bind: group), \(bind: member.issuer), \(bind: member.subject), \(bind: role.rawValue),
                \(bind: now), \(bind: now))
            """)
            .run()
        return (id, .added)
    }

    private func grantStudyAccess(
        study: UUID, to grantee: Grantee, grants: Set<AuthContext.StudyGrant>, now: Date, on transaction: any Database
    ) async throws -> [AuthContext.StudyGrant] {
        let (group, membership) = (grantee.group, grantee.membership)
        guard let sql = transaction as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
        guard let owner = try await Study.find(study, on: transaction), owner.$group.id == group else {
            throw ServerError.badRequest("The study does not belong to the team")
        }
        var added: [AuthContext.StudyGrant] = []
        for grant in AuthContext.StudyGrant.allCases where grants.contains(grant) {
            // A grant counts only while the membership it names is active.
            let holders = try await sql.raw("""
                SELECT g.membership_id FROM study_grants g
                JOIN team_memberships m ON m.id = g.membership_id AND m.group_id = g.group_id
                WHERE g.study_id = \(bind: study) AND g.kind = \(bind: grant.rawValue) AND g.revoked_at IS NULL AND m.removed_at IS NULL
                """)
                .all(decodingColumn: "membership_id", as: UUID.self)
            if holders.contains(membership) {
                continue
            }
            // The index allows one unrevoked principal investigator grant per study, also one of a removed membership,
            // which only fixtures leave behind; either holder answers 409 instead of failing on the index.
            if grant == .principalInvestigator {
                let unrevoked = try await sql.raw("""
                    SELECT count(*) AS held FROM study_grants
                    WHERE study_id = \(bind: study) AND kind = \(bind: grant.rawValue) AND revoked_at IS NULL
                    """)
                    .first(decodingColumn: "held", as: Int.self) ?? 0
                guard unrevoked == 0 else { throw ServerError.conflict("The study already has a principal investigator") }
            }
            let id = UUID()
            try await sql.raw("""
                INSERT INTO study_grants (id, study_id, group_id, membership_id, kind, granted_at, granted_by_issuer, granted_by_subject)
                VALUES (\(bind: id), \(bind: study), \(bind: group), \(bind: membership), \(bind: grant.rawValue), \(bind: now),
                    \(bind: auditContext.actor.issuer), \(bind: auditContext.actor.subject))
                """)
                .run()
            try await record(.studyAccessGranted, scope: .study(studyID: study, groupID: group), target: id, on: transaction, version: grant.rawValue)
            added.append(grant)
        }
        return added
    }

    private func record(
        _ action: AuditEvent.Action, scope: AuditEvent.Scope, target: UUID, on transaction: any Database, version: String? = nil
    ) async throws {
        try await AuditRepository.recordMutation(
            .init(context: auditContext, action: action, scope: scope, target: .init(id: target, version: version)), on: transaction
        )
    }
}
