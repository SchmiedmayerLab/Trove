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
import Vapor


struct StudyGrantSchemaTests {
    private struct Team {
        let group: UUID
        let study: UUID
        let membership: UUID
    }

    private static let issuer = TeamMembershipSchemaTests.issuer
    private static let granted = Date(timeIntervalSince1970: 1_800_000_000)

    private static func team(named name: String, on app: Application, sql: any SQLDatabase) async throws -> Team {
        let group = try await GroupFixtures.createGroup(on: app.db, name: name).requireId()
        let study = try await StudyFixtures.createStudy(on: app.db, groupId: group).requireId()
        let membership = UUID()
        try await TeamMembershipSchemaTests.insertMembership(group: group, subject: "member", on: sql, id: membership)
        return Team(group: group, study: study, membership: membership)
    }

    private static func insertGrant(
        study: UUID,
        group: UUID,
        membership: UUID,
        on sql: any SQLDatabase,
        kind: String = "data-reader",
        revokedAt: Date? = nil,
        revokedBy: String? = "administrator"
    ) async throws {
        try await sql.raw("""
            INSERT INTO study_grants (id, study_id, group_id, membership_id, kind, granted_at, granted_by_issuer, granted_by_subject,
                revoked_at, revoked_by_issuer, revoked_by_subject)
            VALUES (\(bind: UUID()), \(bind: study), \(bind: group), \(bind: membership), \(bind: kind), \(bind: granted),
                \(bind: issuer), 'administrator', \(bind: revokedAt), \(bind: revokedAt.map { _ in issuer }), \(bind: revokedAt.flatMap { _ in revokedBy }))
            """)
            .run()
    }

    private static func insertGrant(_ team: Team, on sql: any SQLDatabase, kind: String = "data-reader", revokedAt: Date? = nil) async throws {
        try await insertGrant(study: team.study, group: team.group, membership: team.membership, on: sql, kind: kind, revokedAt: revokedAt)
    }

    @Test
    func grantsNameAMembershipOfTheStudysTeam() async throws {
        try await TestApp.withApp { app, _ in
            let sql = try #require(app.db as? any SQLDatabase)
            let lab = try await Self.team(named: "Lab", on: app, sql: sql)
            let other = try await Self.team(named: "Other", on: app, sql: sql)
            try await Self.insertGrant(lab, on: sql)
            // A membership of another team, with either team named, is refused.
            await #expect(throws: (any Error).self) {
                try await Self.insertGrant(study: lab.study, group: lab.group, membership: other.membership, on: sql)
            }
            await #expect(throws: (any Error).self) {
                try await Self.insertGrant(study: lab.study, group: other.group, membership: other.membership, on: sql)
            }
            await #expect(throws: (any Error).self) {
                try await Self.insertGrant(study: UUID(), group: lab.group, membership: lab.membership, on: sql)
            }
        }
    }

    @Test
    func oneActiveGrantPerKindAndOnePrincipalInvestigatorPerStudy() async throws {
        try await TestApp.withApp { app, _ in
            let sql = try #require(app.db as? any SQLDatabase)
            let lab = try await Self.team(named: "Lab", on: app, sql: sql)
            try await Self.insertGrant(lab, on: sql, revokedAt: Self.granted.addingTimeInterval(60))
            try await Self.insertGrant(lab, on: sql)
            await #expect(throws: (any Error).self) { try await Self.insertGrant(lab, on: sql) }
            try await Self.insertGrant(lab, on: sql, kind: "audit-reader")
            try await Self.insertGrant(lab, on: sql, kind: "principal-investigator")

            let colleague = UUID()
            try await TeamMembershipSchemaTests.insertMembership(group: lab.group, subject: "colleague", on: sql, id: colleague)
            let colleagueTeam = Team(group: lab.group, study: lab.study, membership: colleague)
            try await Self.insertGrant(colleagueTeam, on: sql)
            await #expect(throws: (any Error).self) {
                try await Self.insertGrant(colleagueTeam, on: sql, kind: "principal-investigator")
            }
            try await Self.insertGrant(colleagueTeam, on: sql, kind: "principal-investigator", revokedAt: Self.granted)
        }
    }

    @Test
    func everyGrantKindIsStored() async throws {
        try await TestApp.withApp { app, _ in
            let sql = try #require(app.db as? any SQLDatabase)
            let lab = try await Self.team(named: "Lab", on: app, sql: sql)
            for kind in AuthContext.StudyGrant.allCases {
                try await Self.insertGrant(lab, on: sql, kind: kind.rawValue)
            }
            let kinds = try await sql.raw("SELECT kind FROM study_grants").all(decodingColumn: "kind", as: String.self)
            #expect(Set(kinds) == ["data-reader", "data-exporter", "audit-reader", "study-editor", "principal-investigator"])
        }
    }

    @Test(arguments: ["admin", "researcher", "", "Data-Reader", "data-export"])
    func grantKindsAreDataAuditAndPrincipalInvestigator(kind: String) async throws {
        try await TestApp.withApp { app, _ in
            let sql = try #require(app.db as? any SQLDatabase)
            let lab = try await Self.team(named: "Lab", on: app, sql: sql)
            await #expect(throws: (any Error).self) { try await Self.insertGrant(lab, on: sql, kind: kind) }
        }
    }

    @Test
    func revocationRecordsTimeAndActorTogether() async throws {
        try await TestApp.withApp { app, _ in
            let sql = try #require(app.db as? any SQLDatabase)
            let lab = try await Self.team(named: "Lab", on: app, sql: sql)
            await #expect(throws: (any Error).self) {
                try await Self.insertGrant(
                    study: lab.study, group: lab.group, membership: lab.membership, on: sql, revokedAt: Self.granted, revokedBy: nil
                )
            }
            await #expect(throws: (any Error).self) {
                try await Self.insertGrant(lab, on: sql, revokedAt: Self.granted.addingTimeInterval(-1))
            }
        }
    }

    @Test
    func revocationIsFinalAndTheOnlyChange() async throws {
        try await TestApp.withApp { app, _ in
            let sql = try #require(app.db as? any SQLDatabase)
            let lab = try await Self.team(named: "Lab", on: app, sql: sql)
            try await Self.insertGrant(lab, on: sql)
            for statement: SQLQueryString in [
                "UPDATE study_grants SET kind = 'audit-reader'", "UPDATE study_grants SET granted_by_subject = 'someone'"
            ] {
                await #expect(throws: (any Error).self) { try await sql.raw(statement).run() }
            }
            try await sql.raw("""
                UPDATE study_grants SET revoked_at = granted_at, revoked_by_issuer = granted_by_issuer, revoked_by_subject = 'administrator'
                """)
                .run()
            await #expect(throws: (any Error).self) {
                try await sql.raw("UPDATE study_grants SET revoked_at = NULL, revoked_by_issuer = NULL, revoked_by_subject = NULL").run()
            }
        }
    }

    @Test
    func deletingADraftStudyRemovesItsGrants() async throws {
        try await TestApp.withApp { app, _ in
            let sql = try #require(app.db as? any SQLDatabase)
            let lab = try await Self.team(named: "Lab", on: app, sql: sql)
            try await Self.insertGrant(lab, on: sql)
            try await sql.raw("DELETE FROM studies WHERE id = \(bind: lab.study)").run()
            let remaining = try await sql.raw("SELECT count(*) AS count FROM study_grants").first()?.decode(column: "count", as: Int.self)
            #expect(remaining == 0)
            #expect(try await sql.raw("SELECT count(*) AS count FROM team_memberships").first()?.decode(column: "count", as: Int.self) == 1)
        }
    }
}
