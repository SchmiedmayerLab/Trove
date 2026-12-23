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


/// Administrators of the study's team grant every study grant; the study's principal investigator grants
/// `data-reader`, `data-exporter`, `audit-reader` and `study-editor`. Every grant and revocation is audited in the study's scope.
struct StudyAccessGrantTests {
    private struct Team {
        let id: UUID
        let study: UUID
    }

    static func grant(
        _ kind: Components.Schemas.StudyGrant, to membership: UUID, study: UUID, token: String, app: Application
    ) async throws -> TestingHTTPResponse {
        if kind == .principalInvestigator {
            let listing = try await list(study: study, token: token, app: app)
            let tag = listing.status == .ok
                ? try listing.content.decode(Components.Schemas.StudyAccessGrantList.self).principalInvestigatorStateTag : nil
            return try await namePI(membership, study: study, token: token, tag: tag, app: app)
        }
        return try await app.sendRequest(.POST, "\(apiBasePath)/studies/\(study)/access-grants") { request in
            request.bearerAuth(token)
            try request.encodeJSONBody(Components.Schemas.StudyAccessGrantInput(membershipId: membership.uuidString, kind: kind))
        }
    }

    static func namePI(
        _ membership: UUID, study: UUID, token: String, tag: String?, app: Application
    ) async throws -> TestingHTTPResponse {
        try await app.sendRequest(.POST, "\(apiBasePath)/studies/\(study)/access-grants") { request in
            request.bearerAuth(token)
            if let tag {
                request.headers.replaceOrAdd(name: "If-Match", value: tag)
            }
            try request.encodeJSONBody(Components.Schemas.StudyAccessGrantInput(
                membershipId: membership.uuidString, kind: .principalInvestigator
            ))
        }
    }

    static func piTag(study: UUID, token: String, app: Application) async throws -> String {
        let result = try await list(study: study, token: token, app: app)
        try #require(result.status == .ok)
        return try result.content.decode(Components.Schemas.StudyAccessGrantList.self).principalInvestigatorStateTag
    }

    static func revoke(_ grant: String, study: UUID, token: String, app: Application) async throws -> TestingHTTPResponse {
        try await app.sendRequest(.POST, "\(apiBasePath)/studies/\(study)/access-grants/\(grant)/revoke") { $0.bearerAuth(token) }
    }

    static func list(study: UUID, token: String, app: Application) async throws -> TestingHTTPResponse {
        try await app.sendRequest(.GET, "\(apiBasePath)/studies/\(study)/access-grants") { $0.bearerAuth(token) }
    }

    private static func lab(on app: Application) async throws -> Team {
        let team = try await GroupFixtures.createGroup(on: app.db, name: "Lab").requireId()
        return .init(id: team, study: try await StudyFixtures.createStudy(on: app.db, groupId: team).requireId())
    }

    @Test
    func administratorsGrantEveryKindAlsoToThemselves() async throws {
        try await TeamFixtures.withApp { app in
            let token = try await TeamFixtures.token("administrator", groups: ["/Lab/admin"])
            try await TeamFixtures.assign(["/Lab/researcher"], to: "member")
            let lab = try await Self.lab(on: app)
            let member = try await TeamFixtures.membership(of: "member", in: lab.id, on: app.db)
            let own = try await TeamFixtures.membership(of: "administrator", in: lab.id, on: app.db)
            var granted: [String] = []
            for (kind, holder) in [
                (Components.Schemas.StudyGrant.dataReader, member), (.dataExporter, member), (.auditReader, member), (.studyEditor, member),
                (.principalInvestigator, own)
            ] {
                let response = try await Self.grant(kind, to: holder, study: lab.study, token: token, app: app)
                #expect(response.status == .created)
                let grant = try response.content.decode(Components.Schemas.StudyAccessGrant.self)
                #expect(grant.kind == kind && grant.membershipId == holder.uuidString && grant.revokedAt == nil)
                granted.append(grant.id)
            }
            // Granting a held grant returns it without a new row or event.
            let again = try await Self.grant(.dataReader, to: member, study: lab.study, token: token, app: app)
            #expect(again.status == .ok)
            #expect(try again.content.decode(Components.Schemas.StudyAccessGrant.self).id == granted[0])
            let listed = try await Self.list(study: lab.study, token: token, app: app).content.decode(Components.Schemas.StudyAccessGrantList.self)
            #expect(Set(listed.grants.map(\.id)) == Set(granted))
            let events = try await TeamFixtures.studyAuditRows(on: app.db)
            #expect(events.map(\.action) == Array(repeating: "study.access.granted", count: 5))
            #expect(events.allSatisfy { $0.actor == "administrator" && $0.study == lab.study })
            #expect(events.map(\.version) == ["data-reader", "data-exporter", "audit-reader", "study-editor", "principal-investigator"])
            #expect(try await TeamAuthority.studyGrants(
                of: .init(issuer: TestApp.researcherIssuer, subject: "member"), group: lab.id, study: lab.study, on: app.db
            )[lab.study] == [.dataReader, .dataExporter, .auditReader, .studyEditor])
        }
    }

    @Test
    func thePrincipalInvestigatorManagesReadersOfTheStudyOnly() async throws {
        try await TeamFixtures.withApp { app in
            let investigator = try await TeamFixtures.token("investigator", groups: ["/Lab/researcher", "/Lab/principal-investigator"])
            try await TeamFixtures.assign(["/Lab/researcher"], to: "member")
            let lab = try await Self.lab(on: app)
            let elsewhere = try await StudyFixtures.createStudy(on: app.db, groupId: lab.id, title: "Elsewhere").requireId()
            let sql = try #require(app.db as? any SQLDatabase)
            // The investigator leads the first study only.
            try await sql.raw("""
                UPDATE study_grants SET revoked_at = granted_at, revoked_by_issuer = 'fixture', revoked_by_subject = 'fixture'
                WHERE study_id = \(bind: elsewhere) AND revoked_at IS NULL
                """)
                .run()
            let member = try await TeamFixtures.membership(of: "member", in: lab.id, on: app.db)
            let own = try await TeamFixtures.membership(of: "investigator", in: lab.id, on: app.db)
            let reader = try await Self.grant(.dataReader, to: member, study: lab.study, token: investigator, app: app)
            #expect(reader.status == .created)
            let exporter = try await Self.grant(.dataExporter, to: member, study: lab.study, token: investigator, app: app)
            #expect(exporter.status == .created)
            #expect(try await Self.grant(.auditReader, to: own, study: lab.study, token: investigator, app: app).status == .created)
            #expect(try await Self.grant(.principalInvestigator, to: member, study: lab.study, token: investigator, app: app).status == .forbidden)
            // Outside the study the investigator grants nothing.
            #expect(try await Self.grant(.dataReader, to: member, study: elsewhere, token: investigator, app: app).status == .forbidden)
            #expect(try await Self.grant(.dataExporter, to: member, study: elsewhere, token: investigator, app: app).status == .forbidden)
            #expect(try await Self.list(study: lab.study, token: investigator, app: app).status == .ok)
            let id = try reader.content.decode(Components.Schemas.StudyAccessGrant.self).id
            let revoked = try await Self.revoke(id, study: lab.study, token: investigator, app: app)
            #expect(revoked.status == .ok)
            let revokedAt = try #require(try revoked.content.decode(Components.Schemas.StudyAccessGrant.self).revokedAt)
            // A retry returns the original revocation and writes nothing.
            let retry = try await Self.revoke(id, study: lab.study, token: investigator, app: app)
            #expect(try retry.content.decode(Components.Schemas.StudyAccessGrant.self).revokedAt == revokedAt)
            let active = try await StudyAccessRepository.active(study: lab.study, on: app.db)
            let principal = try #require(active.first { $0.kind == .principalInvestigator })
            #expect(try await Self.revoke(principal.id.uuidString, study: lab.study, token: investigator, app: app).status == .forbidden)
            let exporterID = try exporter.content.decode(Components.Schemas.StudyAccessGrant.self).id
            #expect(try await Self.revoke(exporterID, study: lab.study, token: investigator, app: app).status == .ok)
            #expect(try await TeamFixtures.studyAuditRows(on: app.db).map(\.action) == [
                "study.access.granted", "study.access.granted", "study.access.granted", "study.access.revoked", "study.access.revoked"
            ])
        }
    }

    @Test
    func thePrincipalInvestigatorRevokesEveryKindItGrants() async throws {
        try await TeamFixtures.withApp { app in
            let investigator = try await TeamFixtures.token("investigator", groups: ["/Lab/researcher", "/Lab/principal-investigator"])
            try await TeamFixtures.assign(["/Lab/researcher"], to: "member")
            let lab = try await Self.lab(on: app)
            let member = try await TeamFixtures.membership(of: "member", in: lab.id, on: app.db)
            for kind in [Components.Schemas.StudyGrant.dataReader, .dataExporter, .auditReader, .studyEditor] {
                let granted = try await Self.grant(kind, to: member, study: lab.study, token: investigator, app: app)
                #expect(granted.status == .created)
                let id = try granted.content.decode(Components.Schemas.StudyAccessGrant.self).id
                #expect(try await Self.revoke(id, study: lab.study, token: investigator, app: app).status == .ok)
            }
            let events = try await TeamFixtures.studyAuditRows(on: app.db)
            #expect(events.map(\.action) == Array(repeating: ["study.access.granted", "study.access.revoked"], count: 4).flatMap(\.self))
            #expect(events.map(\.version) == [
                "data-reader", "data-reader", "data-exporter", "data-exporter", "audit-reader", "audit-reader", "study-editor", "study-editor"
            ])
            #expect(try await TeamAuthority.studyGrants(
                of: .init(issuer: TestApp.researcherIssuer, subject: "member"), group: lab.id, study: lab.study, on: app.db
            )[lab.study] == nil)
        }
    }

    @Test
    func othersGrantAndReadNothing() async throws {
        try await TeamFixtures.withApp { app in
            let tokens = [
                try await TeamFixtures.token("member", groups: ["/Lab/researcher", "/Lab/data-reader", "/Lab/audit-reader"]),
                try await TeamFixtures.token("exporter", groups: ["/Lab/researcher", "/Lab/data-exporter"]),
                try await TeamFixtures.token("editor", groups: ["/Lab/researcher", "/Lab/study-editor"]),
                try await TeamFixtures.token("other-administrator", groups: ["/Other/admin"]),
                // The platform administrator role grants no study access.
                try await TeamFixtures.platformToken()
            ]
            let lab = try await Self.lab(on: app)
            try await GroupFixtures.createGroup(on: app.db, name: "Other")
            let member = try await TeamFixtures.membership(of: "member", in: lab.id, on: app.db)
            let existing = try #require(try await StudyAccessRepository.active(study: lab.study, on: app.db).first)
            for token in tokens {
                #expect(try await Self.list(study: lab.study, token: token, app: app).status == .forbidden)
                #expect(try await Self.grant(.dataReader, to: member, study: lab.study, token: token, app: app).status == .forbidden)
                #expect(try await Self.revoke(existing.id.uuidString, study: lab.study, token: token, app: app).status == .forbidden)
            }
            #expect(try await Self.list(study: UUID(), token: tokens[0], app: app).status == .notFound)
            #expect(try await TeamFixtures.studyAuditRows(on: app.db).isEmpty)
            #expect(try await StudyAccessRepository.active(study: lab.study, on: app.db).count == 4)
        }
    }

    @Test
    func grantsGoOnlyToActiveMembersOfTheStudysTeam() async throws {
        try await TeamFixtures.withApp { app in
            let token = try await TeamFixtures.token("administrator", groups: ["/Lab/admin"])
            try await TeamFixtures.assign(["/Other/researcher"], to: "outsider")
            try await TeamFixtures.assign(["/Lab/researcher"], to: "former")
            let lab = try await Self.lab(on: app)
            let other = try await GroupFixtures.createGroup(on: app.db, name: "Other").requireId()
            let outsider = try await TeamFixtures.membership(of: "outsider", in: other, on: app.db)
            let former = try await TeamFixtures.membership(of: "former", in: lab.id, on: app.db)
            try await TeamFixtures.removeMembership(from: lab.id, on: app.db, of: "former")
            #expect(try await Self.grant(.dataReader, to: outsider, study: lab.study, token: token, app: app).status == .notFound)
            #expect(try await Self.grant(.dataReader, to: former, study: lab.study, token: token, app: app).status == .conflict)
            #expect(try await Self.grant(.dataReader, to: UUID(), study: lab.study, token: token, app: app).status == .notFound)
            #expect(try await Self.revoke(UUID().uuidString, study: lab.study, token: token, app: app).status == .notFound)
            #expect(try await TeamFixtures.studyAuditRows(on: app.db).isEmpty)
        }
    }

    @Test
    func namingAnotherPrincipalInvestigatorReplacesTheCurrentOne() async throws {
        try await TeamFixtures.withApp { app in
            let token = try await TeamFixtures.token("administrator", groups: ["/Lab/admin"])
            try await TeamFixtures.assign(["/Lab/researcher", "/Lab/principal-investigator"], to: "first")
            try await TeamFixtures.assign(["/Lab/researcher"], to: "second")
            let lab = try await Self.lab(on: app)
            let first = try await TeamFixtures.membership(of: "first", in: lab.id, on: app.db)
            let second = try await TeamFixtures.membership(of: "second", in: lab.id, on: app.db)
            let previous = try #require(try await StudyAccessRepository.active(study: lab.study, on: app.db).first)
            #expect(previous.membershipID == first)
            #expect(try await Self.grant(.principalInvestigator, to: second, study: lab.study, token: token, app: app).status == .created)
            let active = try await StudyAccessRepository.active(study: lab.study, on: app.db)
            #expect(active.map(\.membershipID) == [second])
            let events = try await TeamFixtures.studyAuditRows(on: app.db)
            #expect(Set(events.map(\.action)) == ["study.access.revoked", "study.access.granted"])
            #expect(events.first { $0.action == "study.access.revoked" }?.target == previous.id)
        }
    }

    @Test
    func authorityIsConfirmedAgainOnTheTransaction() async throws {
        try await TeamFixtures.withApp { app in
            try await TeamFixtures.assign(["/Lab/admin"], to: "administrator")
            try await TeamFixtures.assign(["/Lab/researcher", "/Lab/principal-investigator"], to: "investigator")
            try await TeamFixtures.assign(["/Lab/admin"], to: TeamFixtures.disabledAccount)
            let lab = try await Self.lab(on: app)
            let authorization = app.grove[AuthorizationService.self]
            func prepare(_ context: AuthContext) async throws -> StudyAccessAdministration {
                try await AuthContext.$current.withValue(context) { try await authorization.prepareStudyAccess(studyID: lab.study) }
            }
            func authorize(_ access: StudyAccessAdministration, kind: AuthContext.StudyGrant) async throws {
                _ = try await app.db.transaction { try await authorization.authorizeStudyAccess(access, kind: kind, on: $0) }
            }
            let forbidden: @Sendable (any Error) -> Bool = { ($0 as? ServerError)?.status == .forbidden }
            // Refused before anything is prepared: a disabled account, a delegated and an expired token.
            for context in [
                TeamFixtures.context(TeamFixtures.disabledAccount),
                TeamFixtures.context("administrator", access: .delegatedDraft, delegationID: UUID()),
                TeamFixtures.context("administrator", delegationID: UUID()),
                TeamFixtures.context("administrator", expiry: Date().addingTimeInterval(-1))
            ] {
                await #expect { _ = try await prepare(context) } throws: { forbidden($0) }
            }
            // A demotion and a revocation that commit after the preparation end the authority.
            let administrator = try await prepare(TeamFixtures.context("administrator"))
            let investigator = try await prepare(TeamFixtures.context("investigator"))
            try await authorize(administrator, kind: .principalInvestigator)
            try await authorize(investigator, kind: .dataReader)
            await #expect { try await authorize(investigator, kind: .principalInvestigator) } throws: { forbidden($0) }
            try await TeamFixtures.changeRole(in: lab.id, to: .researcher, on: app.db, of: "administrator")
            let principal = try #require(try await StudyAccessRepository.active(study: lab.study, on: app.db).first)
            let fixture = AuditActor(issuer: TestApp.researcherIssuer, subject: "fixture")
            try await app.db.transaction { _ = try await StudyAccessRepository.revoke(principal, by: fixture, on: $0) }
            await #expect { try await authorize(administrator, kind: .dataReader) } throws: { forbidden($0) }
            await #expect { try await authorize(investigator, kind: .dataReader) } throws: { forbidden($0) }
        }
    }
}


extension StudyAccessGrantTests {
    @Test
    func vacantPITagsDoNotRepeatAndOtherGrantsNeedNoPrecondition() async throws {
        try await TeamFixtures.withApp { app in
            let token = try await TeamFixtures.token("administrator", groups: ["/Lab/admin"])
            try await TeamFixtures.assign(["/Lab/researcher"], to: "member")
            let lab = try await Self.lab(on: app)
            let member = try await TeamFixtures.membership(of: "member", in: lab.id, on: app.db)
            let vacant = try await Self.piTag(study: lab.study, token: token, app: app)
            #expect(try await Self.namePI(member, study: lab.study, token: token, tag: nil, app: app).status == .preconditionFailed)
            #expect(try await Self.namePI(member, study: lab.study, token: token, tag: "W/" + vacant, app: app).status == .badRequest)
            let first = try await Self.namePI(member, study: lab.study, token: token, tag: vacant, app: app)
            #expect(first.status == .created)
            let grant = try first.content.decode(Components.Schemas.StudyAccessGrant.self)
            let active = try await Self.piTag(study: lab.study, token: token, app: app)
            #expect(active != vacant)
            #expect(try await Self.grant(.dataReader, to: member, study: lab.study, token: token, app: app).status == .created)
            #expect(try await Self.piTag(study: lab.study, token: token, app: app) == active)
            #expect(try await Self.revoke(grant.id, study: lab.study, token: token, app: app).status == .ok)
            let vacantAgain = try await Self.piTag(study: lab.study, token: token, app: app)
            #expect(vacantAgain != vacant && vacantAgain != active)
            #expect(try await Self.namePI(member, study: lab.study, token: token, tag: vacant, app: app).status == .preconditionFailed)
            let second = try await Self.namePI(member, study: lab.study, token: token, tag: vacantAgain, app: app)
            #expect(second.status == .created)
            let secondGrant = try second.content.decode(Components.Schemas.StudyAccessGrant.self)
            #expect(secondGrant.id != grant.id)
            let reviewed = try await Self.piTag(study: lab.study, token: token, app: app)
            let held = try await Self.namePI(member, study: lab.study, token: token, tag: reviewed, app: app)
            #expect(held.status == .ok)
            #expect(try held.content.decode(Components.Schemas.StudyAccessGrant.self).id == secondGrant.id)
            let sibling = try await StudyFixtures.createStudy(on: app.db, groupId: lab.id).requireID()
            #expect(try await Self.namePI(member, study: sibling, token: token, tag: reviewed, app: app).status == .badRequest)
        }
    }
}
