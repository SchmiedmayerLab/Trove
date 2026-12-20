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


struct TeamMembershipSeedTests {
    private static let member = AuditActor(issuer: TestApp.researcherIssuer, subject: "seeded-member")
    private static let colleague = AuditActor(issuer: TestApp.researcherIssuer, subject: "seeded-colleague")

    private static func seed(on app: Application) -> TeamMembershipSeed {
        .init(database: app.db, auditContext: .developmentSeed())
    }

    /// Action, scope and target version of each audit event, in the order they were written.
    private static func auditTrail(on app: Application) async throws -> [String] {
        let sql = try #require(app.db as? any SQLDatabase)
        return try await sql.raw("""
            SELECT action, scope_kind, target_version, actor_issuer, actor_subject FROM audit_events
            ORDER BY occurred_at, action, target_version
            """)
            .all()
            .map { row in
                #expect(try row.decode(column: "actor_issuer", as: String.self) == "urn:trove:system")
                #expect(try row.decode(column: "actor_subject", as: String.self) == "development-seed")
                let version = try row.decode(column: "target_version", as: String?.self).map { " \($0)" } ?? ""
                return "\(try row.decode(column: "action", as: String.self)) \(try row.decode(column: "scope_kind", as: String.self))\(version)"
            }
    }

    private static func count(_ table: String, on app: Application) async throws -> Int {
        let sql = try #require(app.db as? any SQLDatabase)
        return try #require(try await sql.raw("SELECT count(*) AS count FROM \(ident: table)").first(decodingColumn: "count", as: Int.self))
    }

    @Test
    func seedCreatesTheTeamMembershipAndGrantsOnceWithAudit() async throws {
        try await TestApp.withApp { app, _ in
            let seed = Self.seed(on: app)
            #expect(try await seed.seed(team: "Lab", member: Self.member, role: .admin) == .init(teamCreated: true, membership: .added))
            // swiftlint:disable:next first_where - Fluent query builder, not a Sequence
            let group = try #require(try await Group.query(on: app.db).filter(\.$name == "Lab").first()).requireId()
            let study = try await StudyFixtures.createStudy(on: app.db, groupId: group).requireId()

            let granted = try await seed.seed(
                team: "Lab", member: Self.member, role: .admin, study: study, grants: [.principalInvestigator, .dataExporter, .dataReader]
            )
            #expect(granted == .init(membership: .existing, grantsAdded: [.dataReader, .dataExporter, .principalInvestigator]))
            #expect(try await seed.seed(team: "Lab", member: Self.member, role: .admin, study: study, grants: [.dataReader]) == .init())

            let trail = try await Self.auditTrail(on: app)
            #expect(trail.prefix(2) == ["team.created group", "team.member.added group admin"])
            // The grants of one seed are written in one transaction, possibly at the same time.
            #expect(trail.dropFirst(2).sorted() == [
                "study.access.granted study data-exporter", "study.access.granted study data-reader",
                "study.access.granted study principal-investigator"
            ])
            #expect(try await Self.count("team_memberships", on: app) == 1)
            #expect(try await Self.count("study_grants", on: app) == 3)
        }
    }

    @Test
    func seedKeepsTheRoleOfAnActiveMembershipAndDoesNotAddARemovedMember() async throws {
        try await TestApp.withApp { app, _ in
            let seed = Self.seed(on: app)
            let group = try await GroupFixtures.createGroup(on: app.db, name: "Lab").requireId()
            let study = try await StudyFixtures.createStudy(on: app.db, groupId: group).requireId()
            #expect(try await seed.seed(team: "Lab", member: Self.member, role: .researcher).membership == .added)
            #expect(try await seed.seed(team: "Lab", member: Self.member, role: .admin).membership == .existing)

            // An administrator removed the member; the next seed, as at every start of the development server, adds
            // neither the membership nor a grant.
            let sql = try #require(app.db as? any SQLDatabase)
            try await sql.raw("""
                UPDATE team_memberships SET version = version + 1, removed_at = \(bind: Date()), removed_by_issuer = 'urn:trove:test', removed_by_subject = 'administrator'
                WHERE member_subject = \(bind: Self.member.subject)
                """)
                .run()
            let removed = try await seed.seed(team: "Lab", member: Self.member, role: .admin, study: study, grants: [.dataReader])
            #expect(removed == .init(membership: .removed))

            #expect(try await Self.auditTrail(on: app) == ["team.member.added group researcher"])
            #expect(try await Self.count("team_memberships", on: app) == 1)
            #expect(try await Self.count("study_grants", on: app) == 0)
            let role = try await sql.raw("SELECT role FROM team_memberships").first(decodingColumn: "role", as: String.self)
            #expect(role == "researcher")
        }
    }

    @Test
    func seedRefusesGrantsOutsideTheTeamAndASecondPrincipalInvestigator() async throws {
        try await TestApp.withApp { app, _ in
            let seed = Self.seed(on: app)
            let lab = try await GroupFixtures.createGroup(on: app.db, name: "Lab").requireId()
            let other = try await GroupFixtures.createGroup(on: app.db, name: "Other").requireId()
            let study = try await StudyFixtures.createStudy(on: app.db, groupId: lab).requireId()
            let foreign = try await StudyFixtures.createStudy(on: app.db, groupId: other).requireId()
            _ = try await seed.seed(team: "Lab", member: Self.member, role: .admin, study: study, grants: [.principalInvestigator])
            let before = try await Self.auditTrail(on: app)

            await #expect(throws: ServerError.self) {
                try await seed.seed(team: "Lab", member: Self.colleague, role: .researcher, study: foreign, grants: [.dataReader])
            }
            await #expect(throws: ServerError.self) {
                try await seed.seed(team: "Lab", member: Self.colleague, role: .researcher, study: study, grants: [.principalInvestigator])
            }
            await #expect(throws: ServerError.self) {
                try await seed.seed(team: "Lab", member: Self.colleague, role: .researcher, grants: [.dataReader])
            }
            // A refused seed leaves no membership or audit event behind.
            #expect(try await Self.auditTrail(on: app) == before)
            #expect(try await Self.count("team_memberships", on: app) == 1)
        }
    }

    /// A principal investigator grant of a removed membership, which only fixtures leave unrevoked, still holds the
    /// study's place: the seed answers 409 instead of failing on the unique index.
    @Test
    func seedRefusesASecondPrincipalInvestigatorBesideAnUnrevokedGrantOfARemovedMembership() async throws {
        try await TestApp.withApp { app, _ in
            let seed = Self.seed(on: app)
            let lab = try await GroupFixtures.createGroup(on: app.db, name: "Lab").requireId()
            let study = try await StudyFixtures.createStudy(on: app.db, groupId: lab).requireId()
            _ = try await seed.seed(team: "Lab", member: Self.member, role: .admin, study: study, grants: [.principalInvestigator])
            let sql = try #require(app.db as? any SQLDatabase)
            try await sql.raw("""
                UPDATE team_memberships SET version = version + 1, removed_at = \(bind: Date()), removed_by_issuer = 'urn:trove:test', removed_by_subject = 'administrator'
                WHERE member_subject = \(bind: Self.member.subject)
                """)
                .run()
            await #expect {
                try await seed.seed(team: "Lab", member: Self.colleague, role: .admin, study: study, grants: [.principalInvestigator])
            } throws: { ($0 as? ServerError)?.status == .conflict }
            #expect(try await Self.count("study_grants", on: app) == 1)
        }
    }

    @Test
    func fixturesWriteTheTokenPathsOfTheirOwnTeam() async throws {
        let groups = ["/Lab/admin", "/Lab/data-reader", "/Lab/audit-reader", "/Other/principal-investigator", "/Unrelated/researcher"]
        try await TestApp.withApp(token: .researcher(groups: groups)) { app, _ in
            let sql = try #require(app.db as? any SQLDatabase)
            let lab = try await GroupFixtures.createGroup(on: app.db, name: "Lab").requireId()
            let other = try await GroupFixtures.createGroup(on: app.db, name: "Other").requireId()
            try await StudyFixtures.createStudy(on: app.db, groupId: lab)
            try await StudyFixtures.createStudy(on: app.db, groupId: other)
            let memberships = try await sql.raw("SELECT group_id, member_subject, role FROM team_memberships").all().map {
                try ($0.decode(column: "group_id", as: UUID.self), $0.decode(column: "member_subject", as: String.self),
                     $0.decode(column: "role", as: String.self))
            }
            #expect(memberships.count == 1)
            #expect(memberships.first?.0 == lab && memberships.first?.1 == TeamFixtures.researcherSubject && memberships.first?.2 == "admin")
            // The other team has no membership, so its path grants nothing.
            let grants = try await sql.raw("SELECT kind FROM study_grants ORDER BY kind").all(decodingColumn: "kind", as: String.self)
            #expect(grants == ["audit-reader", "data-reader"])
        }
    }
}
