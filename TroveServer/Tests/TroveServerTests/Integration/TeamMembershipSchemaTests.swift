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
import Testing
@testable import TroveServer


struct TeamMembershipSchemaTests {
    static let issuer = TestApp.researcherIssuer

    static func insertMembership(
        group: UUID,
        subject: String,
        on sql: any SQLDatabase,
        role: String = "researcher",
        removedAt: Date? = nil,
        id: UUID = UUID()
    ) async throws {
        let created = Date(timeIntervalSince1970: 1_800_000_000)
        try await sql.raw("""
            INSERT INTO team_memberships (id, group_id, member_issuer, member_subject, role, created_at, updated_at,
                removed_at, removed_by_issuer, removed_by_subject)
            VALUES (\(bind: id), \(bind: group), \(bind: issuer), \(bind: subject), \(bind: role), \(bind: created), \(bind: created),
                \(bind: removedAt), \(bind: removedAt.map { _ in issuer }), \(bind: removedAt.map { _ in "administrator" }))
            """)
            .run()
    }

    private static func insertInvitation(
        group: UUID,
        on sql: any SQLDatabase,
        kind: String = "account",
        identity: String = "jdoe",
        revoked: Bool = false,
        accepted: UUID? = nil
    ) async throws {
        let created = Date(timeIntervalSince1970: 1_800_000_000)
        let later = created.addingTimeInterval(60)
        try await sql.raw("""
            INSERT INTO team_invitations (id, group_id, identity_kind, identity, role, created_by_issuer, created_by_subject,
                created_at, expires_at, revoked_at, revoked_by_issuer, revoked_by_subject,
                accepted_at, accepted_issuer, accepted_subject, membership_id)
            VALUES (\(bind: UUID()), \(bind: group), \(bind: kind), \(bind: identity), 'researcher', \(bind: issuer), 'administrator',
                \(bind: created), \(bind: created.addingTimeInterval(86_400)),
                \(bind: revoked ? later : nil), \(bind: revoked ? issuer : nil), \(bind: revoked ? "administrator" : nil),
                \(bind: accepted.map { _ in later }), \(bind: accepted.map { _ in issuer }), \(bind: accepted.map { _ in "member" }),
                \(bind: accepted))
            """)
            .run()
    }

    @Test
    func oneActiveMembershipPerMemberAndTeam() async throws {
        try await TestApp.withApp { app, _ in
            let sql = try #require(app.db as? any SQLDatabase)
            let group = try await GroupFixtures.createGroup(on: app.db).requireId()
            try await Self.insertMembership(group: group, subject: "member", on: sql, removedAt: Date(timeIntervalSince1970: 1_800_000_060))
            try await Self.insertMembership(group: group, subject: "member", on: sql)
            await #expect(throws: (any Error).self) {
                try await Self.insertMembership(group: group, subject: "member", on: sql, role: "admin")
            }
            try await Self.insertMembership(group: group, subject: "other", on: sql, role: "admin")
        }
    }

    @Test(arguments: ["owner", "", "Admin"])
    func membershipRolesAreAdministratorOrResearcher(role: String) async throws {
        try await TestApp.withApp { app, _ in
            let sql = try #require(app.db as? any SQLDatabase)
            let group = try await GroupFixtures.createGroup(on: app.db).requireId()
            await #expect(throws: (any Error).self) {
                try await Self.insertMembership(group: group, subject: "member", on: sql, role: role)
            }
        }
    }

    @Test
    func membershipRemovalRecordsTimeAndActorTogether() async throws {
        try await TestApp.withApp { app, _ in
            let sql = try #require(app.db as? any SQLDatabase)
            let group = try await GroupFixtures.createGroup(on: app.db).requireId()
            let created = Date(timeIntervalSince1970: 1_800_000_000)
            await #expect(throws: (any Error).self) {
                try await sql.raw("""
                    INSERT INTO team_memberships (id, group_id, member_issuer, member_subject, role, created_at, updated_at, removed_at)
                    VALUES (\(bind: UUID()), \(bind: group), \(bind: Self.issuer), 'member', 'researcher',
                        \(bind: created), \(bind: created), \(bind: created))
                    """)
                    .run()
            }
            await #expect(throws: (any Error).self) {
                try await Self.insertMembership(group: group, subject: "member", on: sql, removedAt: created.addingTimeInterval(-1))
            }
        }
    }

    @Test
    func invitationsAreEitherAcceptedOrRevokedWithTheirActor() async throws {
        try await TestApp.withApp { app, _ in
            let sql = try #require(app.db as? any SQLDatabase)
            let group = try await GroupFixtures.createGroup(on: app.db).requireId()
            let membership = UUID()
            try await Self.insertMembership(group: group, subject: "member", on: sql, id: membership)
            try await Self.insertInvitation(group: group, on: sql)
            try await Self.insertInvitation(group: group, on: sql, kind: "email", identity: "jdoe@example.com", revoked: true)
            try await Self.insertInvitation(group: group, on: sql, accepted: membership)
            // An accepted invitation refers to a membership of its own team.
            let other = try await GroupFixtures.createGroup(on: app.db, name: "Other").requireId()
            await #expect(throws: (any Error).self) {
                try await Self.insertInvitation(group: other, on: sql, accepted: membership)
            }
            await #expect(throws: (any Error).self) {
                try await Self.insertInvitation(group: group, on: sql, revoked: true, accepted: membership)
            }
            await #expect(throws: (any Error).self) {
                try await Self.insertInvitation(group: group, on: sql, kind: "phone")
            }
            await #expect(throws: (any Error).self) {
                let created = Date(timeIntervalSince1970: 1_800_000_000)
                try await sql.raw("""
                    INSERT INTO team_invitations (id, group_id, identity_kind, identity, role, created_by_issuer, created_by_subject,
                        created_at, expires_at, revoked_at)
                    VALUES (\(bind: UUID()), \(bind: group), 'account', 'jdoe', 'researcher', \(bind: Self.issuer), 'administrator',
                        \(bind: created), \(bind: created.addingTimeInterval(86_400)), \(bind: created.addingTimeInterval(60)))
                    """)
                    .run()
            }
            await #expect(throws: (any Error).self) {
                try await Self.insertInvitation(group: group, on: sql, identity: "")
            }
        }
    }

    @Test
    func removalsRevocationsAndAcceptancesAreFinal() async throws {
        try await TestApp.withApp { app, _ in
            let sql = try #require(app.db as? any SQLDatabase)
            let group = try await GroupFixtures.createGroup(on: app.db, name: "Lab").requireId()
            let (active, removed, other) = (UUID(), UUID(), UUID())
            try await Self.insertMembership(group: group, subject: "active", on: sql, id: active)
            let removal = Date(timeIntervalSince1970: 1_800_000_060)
            try await Self.insertMembership(group: group, subject: "removed", on: sql, removedAt: removal, id: removed)
            try await Self.insertMembership(group: group, subject: "other", on: sql, id: other)
            try await Self.insertInvitation(group: group, on: sql, accepted: active)
            try await sql.raw("UPDATE team_memberships SET version = version + 1, role = 'admin' WHERE id = \(bind: active)").run()
            for statement: SQLQueryString in [
                "UPDATE team_memberships SET version = version + 1, removed_at = NULL, removed_by_issuer = NULL, removed_by_subject = NULL WHERE id = \(bind: removed)",
                "UPDATE team_memberships SET version = version + 1, role = 'admin' WHERE id = \(bind: removed)",
                "UPDATE team_memberships SET member_subject = 'someone' WHERE id = \(bind: active)",
                "UPDATE team_invitations SET membership_id = \(bind: other)",
                "UPDATE team_invitations SET revoked_at = accepted_at, revoked_by_issuer = accepted_issuer, revoked_by_subject = 'x'"
            ] {
                await #expect(throws: (any Error).self) { try await sql.raw(statement).run() }
            }
            // Deleting a team deletes its memberships, invitations, studies and study grants.
            let study = try await StudyFixtures.createStudy(on: app.db, groupId: group).requireId()
            try await sql.raw("""
                INSERT INTO study_grants (id, study_id, group_id, membership_id, kind, granted_at, granted_by_issuer, granted_by_subject)
                VALUES (\(bind: UUID()), \(bind: study), \(bind: group), \(bind: active), 'data-reader', \(bind: Date()),
                    \(bind: Self.issuer), 'administrator')
                """)
                .run()
            try await sql.raw("DELETE FROM groups WHERE id = \(bind: group)").run()
            for table in ["team_memberships", "team_invitations", "study_grants"] {
                let remaining = try await sql.raw("SELECT count(*) AS count FROM \(ident: table)").first(decodingColumn: "count", as: Int.self)
                #expect(remaining == 0, "\(table)")
            }
        }
    }

    @Test
    func researcherIdentitiesKeepOneRowPerAccount() async throws {
        try await TestApp.withApp { app, _ in
            let sql = try #require(app.db as? any SQLDatabase)
            let seen = Date(timeIntervalSince1970: 1_800_000_000)
            func insert(kind: String, identity: String, lastSeen: Date) async throws {
                try await sql.raw("""
                    INSERT INTO researcher_identities (issuer, subject, identity_kind, identity, first_seen_at, last_seen_at)
                    VALUES (\(bind: Self.issuer), 'member', \(bind: kind), \(bind: identity), \(bind: seen), \(bind: lastSeen))
                    """)
                    .run()
            }
            await #expect(throws: (any Error).self) { try await insert(kind: "account", identity: "jdoe", lastSeen: seen.addingTimeInterval(-1)) }
            await #expect(throws: (any Error).self) { try await insert(kind: "name", identity: "jdoe", lastSeen: seen) }
            try await insert(kind: "account", identity: "jdoe", lastSeen: seen)
            await #expect(throws: (any Error).self) { try await insert(kind: "email", identity: "jdoe@example.com", lastSeen: seen) }
        }
    }
}
