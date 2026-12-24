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
import Testing
import TroveAPIServer
@testable import TroveServer
import VaporTesting


/// Team roles and study grants come from the memberships that Trove stores, never from token claims.
struct TeamAuthorizationTests {
    /// A token that still carries the identity service's groups claim and a former researcher role.
    private struct LegacyClaims: JWTPayload {
        var iss = TestApp.researcherIssuer
        var aud = KeycloakAudience(value: [TestApp.apiAudience])
        var sub = "claims-only"
        var exp = Date().addingTimeInterval(3600).timeIntervalSince1970
        var email = "claims@example.test"
        var roles = ["trove-researcher"]
        var groups = ["/Test Group/admin", "/Test Group/data-reader", "/Test Group/principal-investigator"]
        var azp = "trove-web"
        var sid = UUID().uuidString

        func verify(using algorithm: some JWTAlgorithm) async throws {}
    }

    /// A researcher token without a roles claim, as Keycloak issues for an account without realm roles.
    private struct RolelessClaims: JWTPayload {
        var iss = TestApp.researcherIssuer
        var aud = KeycloakAudience(value: [TestApp.apiAudience])
        var sub = "roleless"
        var exp = Date().addingTimeInterval(3600).timeIntervalSince1970
        var email = "roleless@example.test"
        var azp = "trove-web"
        var sid = UUID().uuidString

        func verify(using algorithm: some JWTAlgorithm) async throws {}
    }

    private static func get(_ path: String, _ token: String?, on app: Application) async throws -> TestingHTTPResponse {
        try await app.sendRequest(.GET, apiBasePath + path) { $0.bearerAuth(token) }
    }

    @Test
    func groupsClaimAndRealmRolesGrantNoTeamAccess() async throws {
        try await TestApp.withApp { app, _ in
            let group = try await GroupFixtures.createGroup(on: app.db).requireId()
            let study = try await StudyFixtures.createStudy(on: app.db, groupId: group).requireId()
            let keys = JWTKeyCollection()
            await keys.add(hmac: HMACKey(from: TestApp.testSecret), digestAlgorithm: .sha256, kid: "test-key")
            let token = try await keys.sign(LegacyClaims(), kid: "test-key")
            let teams = try await Self.get("/groups", token, on: app)
            #expect(teams.status == .ok)
            #expect(try teams.content.decode([Components.Schemas.GroupResponse].self).isEmpty)
            for path in ["/groups/\(group)", "/groups/\(group)/studies", "/studies/\(study)", "/studies/\(study)/data"] {
                #expect(try await Self.get(path, token, on: app).status == .forbidden, "\(path)")
            }
        }
    }

    @Test
    func roleChangesAndRemovalApplyAtTheNextRequest() async throws {
        try await TestApp.withApp(token: .researcher(groups: ["/Test Group/admin", "/Test Group/data-reader"])) { app, token in
            let group = try await GroupFixtures.createGroup(on: app.db).requireId()
            let study = try await StudyFixtures.createStudy(on: app.db, groupId: group).requireId()
            #expect(try await Self.get("/groups/\(group)", token, on: app).content.decode(Components.Schemas.GroupResponse.self).role == .admin)
            #expect(try await Self.get("/studies/\(study)/data", token, on: app).status == .ok)

            try await TeamFixtures.changeRole(in: group, to: .researcher, on: app.db)
            #expect(try await Self.get("/groups/\(group)", token, on: app).content.decode(Components.Schemas.GroupResponse.self).role == .researcher)

            try await TeamFixtures.removeMembership(from: group, on: app.db)
            #expect(try await Self.get("/groups/\(group)", token, on: app).status == .forbidden)
            // Removing the member ends its study grants as well.
            #expect(try await Self.get("/studies/\(study)/data", token, on: app).status == .forbidden)
            #expect(try await Self.get("/groups", token, on: app).content.decode([Components.Schemas.GroupResponse].self).isEmpty)
        }
    }

    @Test
    func anActiveGrantOfARemovedMembershipGrantsNothing() async throws {
        try await TestApp.withApp(token: .researcher(groups: ["/Test Group/researcher", "/Test Group/data-reader"])) { app, token in
            let group = try await GroupFixtures.createGroup(on: app.db).requireId()
            let study = try await StudyFixtures.createStudy(on: app.db, groupId: group).requireId()
            #expect(try await Self.get("/studies/\(study)/data", token, on: app).status == .ok)
            // Remove only the membership; its grant row stays unrevoked.
            let sql = try #require(app.db as? any SQLDatabase)
            try await sql.raw("""
                UPDATE team_memberships SET version = version + 1, removed_at = \(bind: Date()), removed_by_issuer = \(bind: TestApp.researcherIssuer),
                    removed_by_subject = 'test-fixture'
                WHERE group_id = \(bind: group) AND removed_at IS NULL
                """)
                .run()
            #expect(try await Self.get("/studies/\(study)/data", token, on: app).status == .forbidden)
        }
    }

    @Test
    func studyGrantsApplyOnlyToTheirStudyAndAdministrationGrantsNone() async throws {
        try await TestApp.withApp(token: .researcher(groups: ["/Test Group/admin", "/Test Group/data-reader"])) { app, token in
            let group = try await GroupFixtures.createGroup(on: app.db).requireId()
            let granted = try await StudyFixtures.createStudy(on: app.db, groupId: group, title: "Granted").requireId()
            let other = try await StudyFixtures.createStudy(on: app.db, groupId: group, title: "Other").requireId()
            let sql = try #require(app.db as? any SQLDatabase)
            try await sql.raw("""
                UPDATE study_grants SET revoked_at = \(bind: Date()), revoked_by_issuer = \(bind: TestApp.researcherIssuer),
                    revoked_by_subject = 'test-fixture'
                WHERE study_id = \(bind: other)
                """)
                .run()
            #expect(try await Self.get("/studies/\(granted)/data", token, on: app).status == .ok)
            #expect(try await Self.get("/studies/\(other)/data", token, on: app).status == .forbidden)
            let listed = try await Self.get("/groups/\(group)/studies", token, on: app).content.decode([Components.Schemas.StudyListItem].self)
            #expect(Dictionary(uniqueKeysWithValues: listed.map { ($0.title, $0.grants) }) == ["Granted": [.dataReader], "Other": []])
        }
    }

    @Test
    func teamAdministratorsReadTheAuditRecordOfEveryStudyOfTheTeam() async throws {
        try await TestApp.withApp { app, token in
            let group = try await GroupFixtures.createGroup(on: app.db).requireId()
            let first = try await StudyFixtures.createStudy(on: app.db, groupId: group, title: "First").requireId()
            let second = try await StudyFixtures.createStudy(on: app.db, groupId: group, title: "Second").requireId()
            let other = try await GroupFixtures.createGroup(on: app.db, name: "Other Group").requireId()
            let foreign = try await StudyFixtures.createStudy(on: app.db, groupId: other, title: "Foreign").requireId()
            for study in [first, second] {
                #expect(try await Self.get("/studies/\(study)/audit-events", token, on: app).status == .ok)
                // Administration alone neither inspects nor exports data.
                #expect(try await Self.get("/studies/\(study)/data", token, on: app).status == .forbidden)
            }
            #expect(try await Self.get("/studies/\(foreign)/audit-events", token, on: app).status == .forbidden)

            // The check reads the role on the database it is given, here a transaction, and sees a committed demotion.
            let authorization = app.grove[AuthorizationService.self]
            let actor = AuditActor(issuer: TestApp.researcherIssuer, subject: TeamFixtures.researcherSubject)
            let study = try #require(try await Study.find(first, on: app.db))
            try await app.db.transaction { try await authorization.requireStudyAuditAccess(study, of: actor, on: $0) }
            try await TeamFixtures.changeRole(in: group, to: .researcher, on: app.db)
            await #expect {
                try await app.db.transaction { try await authorization.requireStudyAuditAccess(study, of: actor, on: $0) }
            } throws: { ($0 as? ServerError)?.status == .forbidden }
            #expect(try await Self.get("/studies/\(second)/audit-events", token, on: app).status == .forbidden)
        }
    }

    @Test
    func aRenamedTeamKeepsItsMembers() async throws {
        try await TestApp.withApp { app, token in
            let team = try await GroupFixtures.createGroup(on: app.db)
            team.name = "Renamed Team"
            try await team.save(on: app.db)
            let teams = try await Self.get("/groups", token, on: app).content.decode([Components.Schemas.GroupResponse].self)
            #expect(teams.map(\.name) == ["Renamed Team"])
            #expect(teams.map(\.role) == [.admin])
        }
    }

    @Test
    func researchersWithoutAMembershipAreRefusedBeforeTheBodyIsRead() async throws {
        try await TestApp.withApp(token: .researcher(groups: [])) { app, token in
            // Larger than the authoring body limit: a member receives 413, a researcher without a membership 403.
            let send = {
                try await app.sendRequest(.POST, "\(apiBasePath)/studies/\(UUID())/authoring-jobs") { request in
                    request.bearerAuth(token)
                    request.headers.contentType = .json
                    request.body = .init(data: Data(repeating: UInt8(ascii: " "), count: 400 * 1_024))
                }
            }
            #expect(try await send().status == .forbidden)
            try await GroupFixtures.createGroup(on: app.db)
            try await TeamFixtures.grant(["/Test Group/researcher"], on: app.db)
            #expect(try await send().status == .payloadTooLarge)
        }
    }

    @Test
    func aResearcherTokenWithoutARolesClaimIsAccepted() async throws {
        try await TestApp.withApp { app, _ in
            try await GroupFixtures.createGroup(on: app.db)
            try await TeamFixtures.grant(["/Test Group/researcher"], on: app.db, to: "roleless")
            let keys = JWTKeyCollection()
            await keys.add(hmac: HMACKey(from: TestApp.testSecret), digestAlgorithm: .sha256, kid: "test-key")
            let token = try await keys.sign(RolelessClaims(), kid: "test-key")
            let teams = try await Self.get("/groups", token, on: app)
            #expect(teams.status == .ok)
            #expect(try teams.content.decode([Components.Schemas.GroupResponse].self).map(\.name) == ["Test Group"])
        }
    }

    /// A recheck on an effect's transaction reads memberships at read committed, also when the database defaults to
    /// repeatable read; a recheck on a transaction at another level fails closed instead of reading an older snapshot.
    @Test
    func rechecksReadCommittedMembershipsUnderARepeatableReadDefault() async throws {
        let token = TestApp.Token.researcher(groups: ["/Test Group/researcher", "/Test Group/audit-reader", "/Test Group/data-reader"])
        try await TestApp.withApp(token: token, repeatableReadDefault: true) { app, token in
            guard let sql = app.db as? any SQLDatabase, sql.dialect.name == "postgresql" else {
                return
            }
            let group = try await GroupFixtures.createGroup(on: app.db).requireId()
            let study = try await StudyFixtures.createStudy(on: app.db, groupId: group).requireId()
            // The audit record is read on a transaction that sets read committed first.
            #expect(try await Self.get("/studies/\(study)/audit-events", token, on: app).status == .ok)
            // A data page rechecks the data-reader grant on its disclosure transaction, which sets read committed first.
            #expect(try await Self.get("/studies/\(study)/data", token, on: app).status == .ok)

            let actor = AuditActor(issuer: TestApp.researcherIssuer, subject: TeamFixtures.researcherSubject)
            let authorization = app.grove[AuthorizationService.self]
            await #expect(throws: ServerError.self) {
                try await app.db.transaction { transaction in
                    try await authorization.requireTeamRole(.researcher, in: group, of: actor, on: transaction)
                }
            }
            try await app.db.transaction { transaction in
                try await TeamRows.useReadCommitted(on: transaction)
                try await authorization.requireTeamRole(.researcher, in: group, of: actor, on: transaction)
            }
        }
    }
}


extension TeamAuthorizationTests {
    private struct Identified: Decodable {
        let id: String
    }

    /// Creates a delegation of the study at `base` and revokes it, each answering success.
    private static func createAndRevokeDelegation(at base: String, token: String?, on app: Application) async throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let input = try encoder.encode(Components.Schemas.StudyDelegationInput(
            clientId: "trove-draft-editor", preset: .editStudyDraft, expiresAt: Date().addingTimeInterval(3600)
        ))
        let delegation = try await app.sendRequest(.POST, "\(base)/delegations") { request in
            request.bearerAuth(token)
            request.headers.contentType = .json
            request.body = .init(data: input)
        }
        try #require(delegation.status == .created, "Delegation answered \(delegation.status.code)")
        let grant = try delegation.content.decode(Identified.self)
        let revoked = try await app.sendRequest(.POST, "\(base)/delegations/\(grant.id)/revoke") { $0.bearerAuth(token) }
        #expect(revoked.status == .ok)
    }

    /// The edit, delegation and enrollment rechecks read grants at read committed under a repeatable read default.
    @Test
    func editAndEnrollmentRechecksReadCommittedUnderARepeatableReadDefault() async throws {
        let token = TestApp.Token.researcher(groups: ["/Test Group/researcher", "/Test Group/study-editor", "/Test Group/data-reader"])
        try await TestApp.withApp(token: token, repeatableReadDefault: true) { app, token in
            guard let sql = app.db as? any SQLDatabase, sql.dialect.name == "postgresql" else {
                return
            }
            let group = try await GroupFixtures.createGroup(on: app.db).requireId()
            let study = try await StudyFixtures.createStudy(on: app.db, groupId: group)
            let studyID = try study.requireId()
            let base = "\(apiBasePath)/studies/\(studyID)"
            let created = try await app.sendRequest(.POST, "\(base)/invitation-codes") { request in
                request.bearerAuth(token)
                try request.encodeJSONBody(["count": 1])
            }
            try #require(created.status == .created)
            let code = try #require(try created.content.decode([Identified].self).first)
            #expect(try await Self.get("/studies/\(studyID)/invitation-codes", token, on: app).status == .ok)
            let deleted = try await app.sendRequest(.DELETE, "\(base)/invitation-codes/\(code.id)") { $0.bearerAuth(token) }
            #expect(deleted.status == .noContent)
            #expect(try await Self.get("/studies/\(studyID)/enrollments", token, on: app).status == .ok)
            // A draft write and a delegation recheck the editing grant on their study-locked transactions.
            let edited = try await app.sendRequest(.PATCH, base) { request in
                request.bearerAuth(token)
                request.headers.replaceOrAdd(name: "If-Match", value: "\"\(study.draftRevision)\"")
                request.headers.contentType = .json
                request.body = .init(string: #"{"details":{"sourceLanguage":"en","content":{"en":{"title":"Updated"}}}}"#)
            }
            #expect(edited.status == .ok)
            try await Self.createAndRevokeDelegation(at: base, token: token, on: app)
        }
    }
}
