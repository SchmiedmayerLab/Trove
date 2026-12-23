//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Fluent
import Foundation
import HTTPTypes
import Testing
@testable import TroveServer
import Vapor


/// Team administration: administrators of the team and platform administrators, confirmed again in the transaction.
struct TeamAdministrationAuthorizationTests {
    private static func prepare(
        _ context: AuthContext, team: UUID, app: Application, platformOnly: Bool = false
    ) async throws -> TeamAdministrationAccess {
        try await AuthContext.$current.withValue(context) {
            try await app.grove[AuthorizationService.self].prepareTeamAdministration(groupID: team, platformOnly: platformOnly)
        }
    }

    private static func authorize(_ access: TeamAdministrationAccess, app: Application) async throws -> TeamAdministration {
        try await app.db.transaction { transaction in
            try await app.grove[AuthorizationService.self].authorizeTeamAdministration(access, on: transaction)
        }
    }

    private static func expectStatus(_ status: HTTPResponse.Status, _ body: () async throws -> Void) async {
        await #expect { try await body() } throws: { ($0 as? ServerError)?.status == status }
    }

    @Test
    func aTeamAdministratorAdministersTheTeam() async throws {
        try await TeamFixtures.withApp { app in
            try await TeamFixtures.assign(["/Lab/admin"], to: "administrator")
            let team = try await GroupFixtures.createGroup(on: app.db, name: "Lab").requireId()
            let access = try await Self.prepare(TeamFixtures.context("administrator"), team: team, app: app)
            let administration = try await Self.authorize(access, app: app)
            #expect(administration.actor.actor.subject == "administrator")
            #expect(try administration.group.requireId() == team)
            #expect(!administration.isPlatformAdministrator)
        }
    }

    @Test
    func aDemotionBeforeTheTransactionEndsTheAdministration() async throws {
        try await TeamFixtures.withApp { app in
            try await TeamFixtures.assign(["/Lab/admin"], to: "administrator")
            let team = try await GroupFixtures.createGroup(on: app.db, name: "Lab").requireId()
            let access = try await Self.prepare(TeamFixtures.context("administrator"), team: team, app: app)
            try await TeamFixtures.changeRole(in: team, to: .researcher, on: app.db, of: "administrator")
            await Self.expectStatus(.forbidden) { _ = try await Self.authorize(access, app: app) }
            await Self.expectStatus(.forbidden) { _ = try await Self.prepare(TeamFixtures.context("administrator"), team: team, app: app) }
        }
    }

    @Test
    func membersAdministratorsOfOtherTeamsAndStrangersAreDenied() async throws {
        try await TeamFixtures.withApp { app in
            try await TeamFixtures.assign(["/Lab/researcher"], to: "member")
            try await TeamFixtures.assign(["/Other/admin"], to: "administrator")
            let team = try await GroupFixtures.createGroup(on: app.db, name: "Lab").requireId()
            try await GroupFixtures.createGroup(on: app.db, name: "Other")
            for subject in ["member", "administrator", "stranger"] {
                await Self.expectStatus(.forbidden) { _ = try await Self.prepare(TeamFixtures.context(subject), team: team, app: app) }
                // An unknown team discloses nothing to them.
                await Self.expectStatus(.forbidden) { _ = try await Self.prepare(TeamFixtures.context(subject), team: UUID(), app: app) }
            }
            // The platform role in the token without the live role is not enough.
            let claimed = TeamFixtures.context("member", roles: [TeamFixtures.platformAdminRole])
            await Self.expectStatus(.forbidden) { _ = try await Self.prepare(claimed, team: team, app: app) }
        }
    }

    @Test
    func aDisabledAccountAdministersNoTeam() async throws {
        try await TeamFixtures.withApp { app in
            try await TeamFixtures.assign(["/Lab/admin"], to: TeamFixtures.disabledAccount)
            let team = try await GroupFixtures.createGroup(on: app.db, name: "Lab").requireId()
            // The account is disabled although it holds the team's administrator membership and the platform role.
            let context = TeamFixtures.context(TeamFixtures.disabledAccount, roles: [TeamFixtures.platformAdminRole])
            await Self.expectStatus(.forbidden) { _ = try await Self.prepare(context, team: team, app: app) }
            await Self.expectStatus(.forbidden) { _ = try await Self.prepare(context, team: team, app: app, platformOnly: true) }
        }
    }

    @Test
    func delegatedExpiredAndParticipantTokensAdministerNoTeam() async throws {
        try await TeamFixtures.withApp { app in
            try await TeamFixtures.assign(["/Lab/admin"], to: "administrator")
            let team = try await GroupFixtures.createGroup(on: app.db, name: "Lab").requireId()
            let roles = [TeamFixtures.platformAdminRole]
            let participant = AuthContext(
                issuer: TestApp.participantIssuer,
                subject: TeamFixtures.platformAdministrator,
                email: "",
                roles: [TestApp.participantRole],
                realm: .participant,
                participantRole: TestApp.participantRole,
                executingClientID: "trove-app",
                tokenExpiresAt: Date().addingTimeInterval(3600)
            )
            for subject in ["administrator", TeamFixtures.platformAdministrator] {
                for context in [
                    TeamFixtures.context(subject, roles: roles, access: .delegatedDraft, delegationID: UUID()),
                    TeamFixtures.context(subject, roles: roles, delegationID: UUID()),
                    TeamFixtures.context(subject, roles: roles, expiry: Date().addingTimeInterval(-1)),
                    TeamFixtures.context(subject, roles: roles, expiry: nil),
                    participant
                ] {
                    await Self.expectStatus(.forbidden) { _ = try await Self.prepare(context, team: team, app: app) }
                }
            }
        }
    }

    @Test
    func platformAdministratorsAdministerEveryTeamWithoutAMembership() async throws {
        try await TeamFixtures.withApp { app in
            let team = try await GroupFixtures.createGroup(on: app.db, name: "Lab").requireId()
            let context = TeamFixtures.context(TeamFixtures.platformAdministrator, roles: [TeamFixtures.platformAdminRole])
            for platformOnly in [false, true] {
                let access = try await Self.prepare(context, team: team, app: app, platformOnly: platformOnly)
                let administration = try await Self.authorize(access, app: app)
                #expect(administration.isPlatformAdministrator)
                #expect(administration.actor.actor.subject == TeamFixtures.platformAdministrator)
            }
            await Self.expectStatus(.notFound) { _ = try await Self.prepare(context, team: UUID(), app: app) }
            // A team deleted after the preparation is not found in the transaction.
            let access = try await Self.prepare(context, team: team, app: app)
            try await Group.query(on: app.db).filter(\.$id == team).delete()
            await Self.expectStatus(.notFound) { _ = try await Self.authorize(access, app: app) }
        }
    }

    @Test
    func teamAdministratorsCannotUsePlatformOperations() async throws {
        try await TeamFixtures.withApp { app in
            try await TeamFixtures.assign(["/Lab/admin"], to: "administrator")
            let team = try await GroupFixtures.createGroup(on: app.db, name: "Lab").requireId()
            await Self.expectStatus(.forbidden) {
                _ = try await Self.prepare(TeamFixtures.context("administrator"), team: team, app: app, platformOnly: true)
            }
        }
    }

    @Test
    func withoutAConfiguredRoleNobodyIsAPlatformAdministrator() async throws {
        try await TeamFixtures.withApp(platformAdministration: nil) { app in
            let team = try await GroupFixtures.createGroup(on: app.db, name: "Lab").requireId()
            let context = TeamFixtures.context(TeamFixtures.platformAdministrator, roles: [TeamFixtures.platformAdminRole])
            await Self.expectStatus(.forbidden) { _ = try await Self.prepare(context, team: team, app: app) }
        }
    }
}
