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
import TroveAPIServer
@testable import TroveServer
import Vapor
import VaporTesting


/// Administrators of a team and platform administrators list members, change their roles and remove them.
struct TeamMemberTests {
    static func members(_ team: UUID, token: String, app: Application, query: String = "") async throws -> TestingHTTPResponse {
        try await app.sendRequest(.GET, "\(apiBasePath)/groups/\(team)/members\(query)") { $0.bearerAuth(token) }
    }

    static func setRole(
        _ role: Components.Schemas.TeamRole, of membership: UUID, in team: UUID, token: String, app: Application, version: Int64 = 1
    ) async throws -> TestingHTTPResponse {
        try await app.sendRequest(.PATCH, "\(apiBasePath)/groups/\(team)/members/\(membership)") { request in
            request.bearerAuth(token)
            request.headers.replaceOrAdd(name: "If-Match", value: MembershipTag.make(membership, version: version))
            try request.encodeJSONBody(Components.Schemas.TeamMemberRoleInput(role: role))
        }
    }

    static func remove(_ membership: UUID, from team: UUID, token: String, app: Application) async throws -> TestingHTTPResponse {
        try await app.sendRequest(.POST, "\(apiBasePath)/groups/\(team)/members/\(membership)/remove") { $0.bearerAuth(token) }
    }

    @Test
    func administratorsAndPlatformAdministratorsListActiveMembers() async throws {
        try await TeamFixtures.withApp { app in
            let administrator = try await TeamFixtures.token("administrator", groups: ["/Lab/admin"])
            let member = try await TeamFixtures.token("member", groups: ["/Lab/researcher"])
            try await TeamFixtures.assign(["/Lab/researcher"], to: "former")
            let team = try await GroupFixtures.createGroup(on: app.db, name: "Lab").requireId()
            try await TeamFixtures.removeMembership(from: team, on: app.db, of: "former")
            for token in [administrator, try await TeamFixtures.platformToken()] {
                let response = try await Self.members(team, token: token, app: app)
                #expect(response.status == .ok)
                let page = try response.content.decode(Components.Schemas.TeamMemberPage.self)
                #expect(Set(page.members.map(\.role)) == [.admin, .researcher])
                #expect(page.members.count == 2)
                #expect(page.nextAfter == nil)
            }
            let first = try await Self.members(team, token: administrator, app: app, query: "?limit=1").content
                .decode(Components.Schemas.TeamMemberPage.self)
            let cursor = try #require(first.nextAfter)
            let second = try await Self.members(team, token: administrator, app: app, query: "?limit=1&after=\(cursor)").content
                .decode(Components.Schemas.TeamMemberPage.self)
            #expect(first.members.count == 1 && second.members.count == 1 && second.nextAfter == nil)
            #expect(first.members[0].id != second.members[0].id)
            for token in [member, try await TeamFixtures.token("stranger")] {
                #expect(try await Self.members(team, token: token, app: app).status == .forbidden)
                // Paging is checked after the authorization.
                #expect(try await Self.members(team, token: token, app: app, query: "?limit=0").status == .forbidden)
            }
            #expect(try await Self.members(team, token: administrator, app: app, query: "?limit=0").status == .badRequest)
        }
    }

    @Test
    func administratorsChangeRolesWithAnAuditEvent() async throws {
        try await TeamFixtures.withApp { app in
            let token = try await TeamFixtures.token("administrator", groups: ["/Lab/admin"])
            try await TeamFixtures.assign(["/Lab/researcher"], to: "member")
            let team = try await GroupFixtures.createGroup(on: app.db, name: "Lab").requireId()
            let member = try await TeamFixtures.membership(of: "member", in: team, on: app.db)
            let promoted = try await Self.setRole(.admin, of: member, in: team, token: token, app: app)
            #expect(promoted.status == .ok)
            #expect(try promoted.content.decode(Components.Schemas.TeamMember.self).role == .admin)
            #expect(try await TeamAuthority.role(of: .init(issuer: TestApp.researcherIssuer, subject: "member"), in: team, on: app.db) == .admin)
            #expect(try promoted.content.decode(Components.Schemas.TeamMember.self).stateTag == MembershipTag.make(member, version: 2))
            #expect(try await Self.setRole(.researcher, of: member, in: team, token: token, app: app).status == .preconditionFailed)
            // Setting the current role changes nothing.
            #expect(try await Self.setRole(.admin, of: member, in: team, token: token, app: app, version: 2).status == .ok)
            #expect(try await Self.setRole(.researcher, of: member, in: team, token: token, app: app, version: 2).status == .ok)
            #expect(try await TeamFixtures.auditRows(on: app.db) == [
                .init(action: "team.member.role.changed", actor: "administrator", group: team, target: member, version: "admin"),
                .init(action: "team.member.role.changed", actor: "administrator", group: team, target: member, version: "researcher")
            ])
            #expect(try await Self.setRole(.admin, of: UUID(), in: team, token: token, app: app).status == .notFound)
        }
    }

    @Test
    func theLastAdministratorStaysForEveryCaller() async throws {
        try await TeamFixtures.withApp { app in
            let administrator = try await TeamFixtures.token("administrator", groups: ["/Lab/admin"])
            try await TeamFixtures.assign(["/Lab/researcher"], to: "member")
            let team = try await GroupFixtures.createGroup(on: app.db, name: "Lab").requireId()
            let last = try await TeamFixtures.membership(of: "administrator", in: team, on: app.db)
            let member = try await TeamFixtures.membership(of: "member", in: team, on: app.db)
            let platform = try await TeamFixtures.platformToken()
            for token in [administrator, platform] {
                #expect(try await Self.setRole(.researcher, of: last, in: team, token: token, app: app).status == .conflict)
                #expect(try await Self.remove(last, from: team, token: token, app: app).status == .conflict)
            }
            #expect(try await TeamFixtures.auditRows(on: app.db).isEmpty)
            // A platform administrator restores a second administrator by promoting a member; then the first may go.
            #expect(try await Self.setRole(.admin, of: member, in: team, token: platform, app: app).status == .ok)
            #expect(try await Self.remove(last, from: team, token: platform, app: app).status == .ok)
            #expect(try await TeamFixtures.auditRows(on: app.db).map(\.action) == ["team.member.role.changed", "team.member.removed"])
            #expect(try await TeamFixtures.auditRows(on: app.db).allSatisfy { $0.actor == TeamFixtures.platformAdministrator })
        }
    }

    @Test
    func aRemovalEndsTheMembershipItsGrantsAndItsPendingInvitations() async throws {
        try await TeamFixtures.withApp { app in
            let token = try await TeamFixtures.token("administrator", groups: ["/Lab/admin"])
            let reader = try await TeamFixtures.token("member", groups: ["/Lab/researcher", "/Lab/data-reader", "/Lab/audit-reader"])
            let team = try await GroupFixtures.createGroup(on: app.db, name: "Lab").requireId()
            let other = try await GroupFixtures.createGroup(on: app.db, name: "Other").requireId()
            let first = try await StudyFixtures.createStudy(on: app.db, groupId: team).requireId()
            let second = try await StudyFixtures.createStudy(on: app.db, groupId: team, title: "Second").requireId()
            let member = try await TeamFixtures.membership(of: "member", in: team, on: app.db)
            let invitation = try await TeamFixtures.invite("member", identity: "member@example.com", to: team, on: app.db)
            try await TeamFixtures.invite("member-elsewhere", identity: "member@example.com", to: other, on: app.db)
            #expect(try await app.sendRequest(.GET, "\(apiBasePath)/studies/\(first)/data") { $0.bearerAuth(reader) }.status == .ok)

            let response = try await Self.remove(member, from: team, token: token, app: app)
            #expect(response.status == .ok)
            let removed = try response.content.decode(Components.Schemas.TeamMember.self)
            let removedAt = try #require(removed.removedAt)
            #expect(try await app.sendRequest(.GET, "\(apiBasePath)/studies/\(first)/data") { $0.bearerAuth(reader) }.status == .forbidden)
            #expect(try await StudyAccessRepository.active(study: first, on: app.db).isEmpty)
            #expect(try await StudyAccessRepository.active(study: second, on: app.db).isEmpty)
            let sql = try #require(app.db as? any SQLDatabase)
            let pending = try await sql.raw("""
                SELECT id FROM team_invitations WHERE revoked_at IS NULL AND accepted_at IS NULL ORDER BY id
                """)
                .all(decodingColumn: "id", as: UUID.self)
            // The other identity's invitation to this team and the invitation to the other team stay.
            #expect(pending.count == 3 && !pending.contains(invitation))

            let events = try await TeamFixtures.auditRows(on: app.db)
            #expect(Set(events.map(\.action)) == ["team.invitation.revoked", "team.member.removed"])
            #expect(events.first { $0.action == "team.invitation.revoked" }?.target == invitation)
            let studies = try await TeamFixtures.studyAuditRows(on: app.db)
            #expect(studies.count == 4 && studies.allSatisfy { $0.action == "study.access.revoked" && $0.actor == "administrator" })
            #expect(Set(studies.map(\.study)) == [first, second])
            #expect(Set(studies.compactMap(\.version)) == ["data-reader", "audit-reader"])

            // A retry returns the original removal and writes nothing.
            let retry = try await Self.remove(member, from: team, token: token, app: app)
            #expect(try retry.content.decode(Components.Schemas.TeamMember.self).removedAt == removedAt)
            #expect(try await TeamFixtures.auditRows(on: app.db).count == 2)
            #expect(try await Self.setRole(.admin, of: member, in: team, token: token, app: app).status == .conflict)
        }
    }

    @Test
    func principalInvestigatorsListMembersAndCursorsMustBeMemberships() async throws {
        try await TeamFixtures.withApp { app in
            let investigator = try await TeamFixtures.token("investigator", groups: ["/Lab/researcher", "/Lab/principal-investigator"])
            let researcher = try await TeamFixtures.token("researcher", groups: ["/Lab/researcher"])
            try await TeamFixtures.assign(["/Lab/admin"], to: "administrator")
            let team = try await GroupFixtures.createGroup(on: app.db, name: "Lab").requireId()
            try await StudyFixtures.createStudy(on: app.db, groupId: team)
            let page = try await Self.members(team, token: investigator, app: app).content.decode(Components.Schemas.TeamMemberPage.self)
            #expect(page.members.count == 3)
            #expect(try await Self.members(team, token: researcher, app: app).status == .forbidden)
            #expect(try await Self.members(team, token: investigator, app: app, query: "?after=\(UUID())").status == .badRequest)
            // Reading the members grants no change.
            let member = try await TeamFixtures.membership(of: "researcher", in: team, on: app.db)
            #expect(try await Self.setRole(.admin, of: member, in: team, token: investigator, app: app).status == .forbidden)
        }
    }

    @Test
    func aPlatformAdministratorChangesTheRolesOfOthersOnly() async throws {
        try await TeamFixtures.withApp { app in
            try await TeamFixtures.assign(["/Lab/researcher"], to: TeamFixtures.platformAdministrator)
            try await TeamFixtures.assign(["/Lab/admin"], to: "administrator")
            try await TeamFixtures.assign(["/Lab/researcher"], to: "member")
            let team = try await GroupFixtures.createGroup(on: app.db, name: "Lab").requireId()
            let own = try await TeamFixtures.membership(of: TeamFixtures.platformAdministrator, in: team, on: app.db)
            let member = try await TeamFixtures.membership(of: "member", in: team, on: app.db)
            let platform = try await TeamFixtures.platformToken()
            #expect(try await Self.setRole(.admin, of: own, in: team, token: platform, app: app).status == .forbidden)
            #expect(try await Self.setRole(.admin, of: member, in: team, token: platform, app: app).status == .ok)
            #expect(try await TeamFixtures.auditRows(on: app.db).map(\.target) == [member])
        }
    }

    @Test
    func administratorsLeaveAndPrincipalInvestigatorsAreReplacedAfterARemoval() async throws {
        try await TeamFixtures.withApp { app in
            let token = try await TeamFixtures.token("administrator", groups: ["/Lab/admin"])
            try await TeamFixtures.assign(["/Lab/admin"], to: "second")
            try await TeamFixtures.assign(["/Lab/researcher", "/Lab/principal-investigator"], to: "investigator")
            try await TeamFixtures.assign(["/Lab/researcher"], to: "successor")
            let team = try await GroupFixtures.createGroup(on: app.db, name: "Lab").requireId()
            let study = try await StudyFixtures.createStudy(on: app.db, groupId: team).requireId()
            let investigator = try await TeamFixtures.membership(of: "investigator", in: team, on: app.db)
            let successor = try await TeamFixtures.membership(of: "successor", in: team, on: app.db)
            // An expired invitation for the investigator stays as it is.
            let expired = try await TeamFixtures.invite(
                "investigator", identity: "investigator@example.com", to: team, on: app.db, expiresAt: Date().addingTimeInterval(-3_600)
            )
            let sql = try #require(app.db as? any SQLDatabase)
            #expect(try await Self.remove(investigator, from: team, token: token, app: app).status == .ok)
            #expect(try await StudyAccessRepository.active(study: study, on: app.db).isEmpty)
            let revoked = try await sql.raw("SELECT revoked_at FROM team_invitations WHERE id = \(bind: expired)").first()
            #expect(try revoked?.decode(column: "revoked_at", as: Date?.self) == nil)
            let named = try await StudyAccessGrantTests.grant(.principalInvestigator, to: successor, study: study, token: token, app: app)
            #expect(named.status == .created)
            // An administrator removes their own membership while another administrator remains.
            let own = try await TeamFixtures.membership(of: "administrator", in: team, on: app.db)
            #expect(try await Self.remove(own, from: team, token: token, app: app).status == .ok)
            #expect(try await Self.members(team, token: token, app: app).status == .forbidden)
        }
    }

    @Test
    func membershipsOfAnotherTeamAreNotFoundAndPlatformAdministratorsWhoAdministerLeaveTheRole() async throws {
        try await TeamFixtures.withApp { app in
            try await TeamFixtures.assign(["/Lab/admin"], to: TeamFixtures.platformAdministrator)
            try await TeamFixtures.assign(["/Lab/admin"], to: "administrator")
            try await TeamFixtures.assign(["/Other/researcher"], to: "outsider")
            let team = try await GroupFixtures.createGroup(on: app.db, name: "Lab").requireId()
            let other = try await GroupFixtures.createGroup(on: app.db, name: "Other").requireId()
            let outsider = try await TeamFixtures.membership(of: "outsider", in: other, on: app.db)
            let token = try await TeamFixtures.platformToken()
            #expect(try await Self.setRole(.admin, of: outsider, in: team, token: token, app: app).status == .notFound)
            #expect(try await Self.remove(outsider, from: team, token: token, app: app).status == .notFound)
            // As an administrator of the team, the platform administrator changes their own role like any administrator.
            let own = try await TeamFixtures.membership(of: TeamFixtures.platformAdministrator, in: team, on: app.db)
            #expect(try await Self.setRole(.researcher, of: own, in: team, token: token, app: app).status == .ok)
        }
    }

    @Test
    func aPrincipalInvestigatorWhoseGrantEndsListsNoMembers() async throws {
        try await TeamFixtures.withApp { app in
            try await TeamFixtures.assign(["/Lab/researcher", "/Lab/principal-investigator"], to: "investigator")
            let team = try await GroupFixtures.createGroup(on: app.db, name: "Lab").requireId()
            let study = try await StudyFixtures.createStudy(on: app.db, groupId: team).requireId()
            let authorization = app.grove[AuthorizationService.self]
            let access = try await AuthContext.$current.withValue(TeamFixtures.context("investigator")) {
                try await authorization.prepareTeamAdministration(groupID: team, principalInvestigators: true)
            }
            #expect(access.rosterStudy == study)
            // A new grant on another study cannot substitute for the one selected before locking.
            _ = try await StudyFixtures.createStudy(on: app.db, groupId: team)
            // The principal investigator basis never allows a locked, writing administration.
            await #expect {
                _ = try await app.db.transaction { try await authorization.authorizeTeamAdministration(access, on: $0) }
            } throws: { ($0 as? ServerError)?.status == .forbidden }
            let principal = try #require(try await StudyAccessRepository.active(study: study, on: app.db).first)
            let fixture = AuditActor(issuer: TestApp.researcherIssuer, subject: "fixture")
            try await app.db.transaction { _ = try await StudyAccessRepository.revoke(principal, by: fixture, on: $0) }
            await #expect {
                _ = try await app.db.transaction { try await authorization.authorizeTeamAdministration(access, on: $0, lock: false) }
            } throws: { ($0 as? ServerError)?.status == .forbidden }
        }
    }
}


extension TeamMemberTests {
    /// Inserts a pending invitation that an administrator of the team created.
    private static func invitation(
        by creator: String, for identity: String, to team: UUID, on database: any Database
    ) async throws -> UUID {
        let sql = try #require(database as? any SQLDatabase)
        let id = UUID()
        try await sql.raw("""
            INSERT INTO team_invitations (id, group_id, identity_kind, identity, role, created_by_issuer, created_by_subject,
                created_at, expires_at)
            VALUES (\(bind: id), \(bind: team), 'email', \(bind: identity), 'admin', \(bind: TestApp.researcherIssuer), \(bind: creator),
                \(bind: Date()), \(bind: Date().addingTimeInterval(86_400)))
            """)
            .run()
        return id
    }

    private static func pendingInvitations(on database: any Database) async throws -> Set<UUID> {
        let sql = try #require(database as? any SQLDatabase)
        return Set(try await sql.raw("SELECT id FROM team_invitations WHERE revoked_at IS NULL AND accepted_at IS NULL")
            .all(decodingColumn: "id", as: UUID.self))
    }

    /// An invitation outlives no authority of its creator: a demotion from administrator and a removal revoke the
    /// team's pending invitations that the member created, each with an audit event.
    @Test
    func aDemotionOrRemovalRevokesTheInvitationsThatTheMemberCreated() async throws {
        try await TeamFixtures.withApp { app in
            let token = try await TeamFixtures.token("administrator", groups: ["/Lab/admin"])
            try await TeamFixtures.assign(["/Lab/admin"], to: "deputy")
            try await TeamFixtures.assign(["/Lab/admin"], to: "leaving")
            let team = try await GroupFixtures.createGroup(on: app.db, name: "Lab").requireId()
            let deputy = try await TeamFixtures.membership(of: "deputy", in: team, on: app.db)
            let leaving = try await TeamFixtures.membership(of: "leaving", in: team, on: app.db)
            let byDeputy = try await Self.invitation(by: "deputy", for: "colleague@example.com", to: team, on: app.db)
            let byLeaving = try await Self.invitation(by: "leaving", for: "second@example.com", to: team, on: app.db)
            let byAdministrator = try await Self.invitation(by: "administrator", for: "third@example.com", to: team, on: app.db)

            #expect(try await Self.setRole(.researcher, of: deputy, in: team, token: token, app: app).status == .ok)
            #expect(try await Self.pendingInvitations(on: app.db) == [byLeaving, byAdministrator])
            #expect(try await Self.remove(leaving, from: team, token: token, app: app).status == .ok)
            #expect(try await Self.pendingInvitations(on: app.db) == [byAdministrator])
            // Events of one transaction share their time, so their order is not compared.
            let events = try await TeamFixtures.auditRows(on: app.db)
            #expect(events.count == 4)
            for expected in [
                TeamFixtures.AuditRow(action: "team.invitation.revoked", actor: "administrator", group: team, target: byDeputy, version: nil),
                .init(action: "team.member.role.changed", actor: "administrator", group: team, target: deputy, version: "researcher"),
                .init(action: "team.invitation.revoked", actor: "administrator", group: team, target: byLeaving, version: nil),
                .init(action: "team.member.removed", actor: "administrator", group: team, target: leaving, version: nil)
            ] {
                #expect(events.contains(expected))
            }
        }
    }
}
