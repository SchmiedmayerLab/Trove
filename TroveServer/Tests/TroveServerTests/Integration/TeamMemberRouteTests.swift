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


/// The member and study grant routes deny callers without authority before they change or read anything, and a change
/// whose audit event cannot be written changes nothing.
struct TeamMemberRouteTests {
    static func authRequests(
        group: UUID = dummyUUID,
        membership: UUID = dummyUUID,
        study: UUID = dummyUUID,
        grant: UUID = dummyUUID,
        principalInvestigatorStateTag: String? = nil
    ) -> [AuthRouteRequest] {
        let member = "\(apiBasePath)/groups/\(group.uuidString)/members/\(membership.uuidString)"
        let grants = "\(apiBasePath)/studies/\(study.uuidString)/access-grants"
        return [
            .init(.GET, "\(apiBasePath)/groups/\(group.uuidString)/members"),
            .init(
                .PATCH, member, body: Components.Schemas.TeamMemberRoleInput(role: .admin), stateTag: MembershipTag.make(membership, version: 1)
            ),
            .init(.POST, "\(member)/remove"),
            .init(.GET, grants),
            .init(
                .POST,
                grants,
                body: Components.Schemas.StudyAccessGrantInput(membershipId: membership.uuidString, kind: .principalInvestigator),
                stateTag: principalInvestigatorStateTag
            ),
            .init(.POST, "\(grants)/\(grant.uuidString)/revoke")
        ]
    }

    @Test
    func callersWithoutAuthorityChangeNothing() async throws {
        try await TeamFixtures.withApp { app in
            let tokens = [
                try await TeamFixtures.token("member", groups: ["/Lab/researcher", "/Lab/data-reader"]),
                try await TeamFixtures.token("stranger"),
                try await TeamFixtures.token("other-administrator", groups: ["/Other/admin"])
            ]
            try await TeamFixtures.assign(["/Lab/admin"], to: "administrator")
            let team = try await GroupFixtures.createGroup(on: app.db, name: "Lab").requireId()
            try await GroupFixtures.createGroup(on: app.db, name: "Other")
            let study = try await StudyFixtures.createStudy(on: app.db, groupId: team).requireId()
            let membership = try await TeamFixtures.membership(of: "administrator", in: team, on: app.db)
            let grant = try #require(try await StudyAccessRepository.active(study: study, on: app.db).first)
            for request in Self.authRequests(group: team, membership: membership, study: study, grant: grant.id) {
                try await request.expectStatus(.unauthorized, on: app, token: nil)
                for token in tokens {
                    try await request.expectStatus(.forbidden, on: app, token: token)
                }
            }
            let administrator = AuditActor(issuer: TestApp.researcherIssuer, subject: "administrator")
            #expect(try await TeamAuthority.role(of: administrator, in: team, on: app.db) == .admin)
            #expect(try await StudyAccessRepository.active(study: study, on: app.db).map(\.id) == [grant.id])
            #expect(try await TeamFixtures.auditRows(on: app.db).isEmpty)
            #expect(try await TeamFixtures.studyAuditRows(on: app.db).isEmpty)
        }
    }

    @Test
    func aFailedAuditWriteRollsBackTheChange() async throws {
        try await TeamFixtures.withApp { app in
            let token = try await TeamFixtures.token("administrator", groups: ["/Lab/admin"])
            try await TeamFixtures.assign(["/Lab/researcher", "/Lab/data-reader"], to: "member")
            let team = try await GroupFixtures.createGroup(on: app.db, name: "Lab").requireId()
            let study = try await StudyFixtures.createStudy(on: app.db, groupId: team).requireId()
            let membership = try await TeamFixtures.membership(of: "member", in: team, on: app.db)
            try await TeamFixtures.invite("member", identity: "member@example.com", to: team, on: app.db)
            let grant = try #require(try await StudyAccessRepository.active(study: study, on: app.db).first { $0.membershipID == membership })
            let tag = try await StudyAccessGrantTests.piTag(study: study, token: token, app: app)
            try await TestDatabase.rejectAuditInserts(on: app.db)
            let requests = Self.authRequests(group: team, membership: membership, study: study, grant: grant.id, principalInvestigatorStateTag: tag)
            for request in requests where request.method != .GET {
                let response = try await request.send(on: app, token: token)
                // The change itself is authorized, so only the failed audit write refuses it.
                #expect(response.status == .internalServerError, "\(request.method.rawValue) \(request.path) answered \(response.status.code)")
            }
            let sql = try #require(app.db as? any SQLDatabase)
            let row = try #require(try await sql.raw("SELECT role, removed_at FROM team_memberships WHERE id = \(bind: membership)").first())
            #expect(try row.decode(column: "role", as: String.self) == "researcher")
            #expect(try row.decode(column: "removed_at", as: Date?.self) == nil)
            #expect(try await StudyAccessRepository.active(study: study, on: app.db).map(\.id) == [grant.id])
            let pending = try await sql.raw("SELECT count(*) AS count FROM team_invitations WHERE revoked_at IS NULL").first()
            #expect(try pending?.decode(column: "count", as: Int.self) == 2)
        }
    }
}
