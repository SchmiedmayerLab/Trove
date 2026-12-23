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


/// The teams that a deployment names are created once, with pending administrator invitations, and are never created
/// or invited again after the first start that provisioned them.
struct InitialTeamsTests {
    private struct Invitation {
        let identity: String
        let role: String
        let creator: String
        let days: Double
    }

    private static let accounts = try? TeamInvitationSettings(identityClaim: "preferred_username", allowedDomains: ["example.edu"])

    private static func teams(_ json: String, invitations: TeamInvitationSettings? = accounts) throws -> InitialTeams {
        try InitialTeams(json: Data(json.utf8), invitations: #require(invitations))
    }

    private static func provision(_ json: String, on app: Application) async throws -> [InitialTeams.Outcome] {
        try await teams(json).provision(on: app.db, auditContext: .initialTeams())
    }

    private static func count(_ table: String, on app: Application) async throws -> Int {
        let sql = try #require(app.db as? any SQLDatabase)
        return try #require(try await sql.raw("SELECT count(*) AS count FROM \(ident: table)").first(decodingColumn: "count", as: Int.self))
    }

    private static func invitations(on app: Application) async throws -> [Invitation] {
        let sql = try #require(app.db as? any SQLDatabase)
        return try await sql.raw("""
            SELECT identity, role, created_by_issuer, created_by_subject, created_at, expires_at FROM team_invitations ORDER BY identity
            """)
            .all()
            .map { row in
                let creator = "\(try row.decode(column: "created_by_issuer", as: String.self)) \(try row.decode(column: "created_by_subject", as: String.self))"
                let lifetime = try row.decode(column: "expires_at", as: Date.self).timeIntervalSince(row.decode(column: "created_at", as: Date.self))
                return Invitation(
                    identity: try row.decode(column: "identity", as: String.self),
                    role: try row.decode(column: "role", as: String.self),
                    creator: creator,
                    days: lifetime / 86_400
                )
            }
    }

    @Test
    func theFirstStartCreatesEachTeamWithAdministratorInvitationsAndAudit() async throws {
        try await TeamFixtures.withApp(teamInvitations: Self.accounts) { app in
            let outcomes = try await Self.provision("""
                [{"name": " Cardiology Lab ", "administrators": ["JDoe", "asmith"]}, {"name": "Sleep", "administrators": ["bchen"]}]
                """, on: app)
            #expect(outcomes == [.created(invitations: 2), .created(invitations: 1)])
            let groups = try await Group.query(on: app.db).sort(\.$name).all()
            #expect(groups.map(\.name) == ["Cardiology Lab", "Sleep"])
            #expect(groups.map(\.id) == ["Cardiology Lab", "Sleep"].map(InitialTeams.id(name:)))
            let invitations = try await Self.invitations(on: app)
            #expect(invitations.map(\.identity) == ["asmith", "bchen", "jdoe"])
            #expect(invitations.allSatisfy { $0.role == "admin" && $0.creator == "urn:trove:system initial-teams" })
            #expect(invitations.allSatisfy { abs($0.days - 30) < 0.001 })
            #expect(try await Self.count("team_memberships", on: app) == 0)
            #expect(try await Self.count("initial_teams", on: app) == 2)
            let events = try await TeamFixtures.auditRows(on: app.db)
            #expect(events.allSatisfy { $0.actor == "initial-teams" })
            #expect(events.map(\.action).sorted() == ["team.created", "team.created"] + Array(repeating: "team.invitation.created", count: 3))
            #expect(events.filter { $0.action == "team.invitation.created" }.allSatisfy { $0.version == "admin" })
        }
    }

    @Test
    func laterStartsChangeNothing() async throws {
        try await TeamFixtures.withApp(teamInvitations: Self.accounts) { app in
            let json = #"[{"name": "Lab", "administrators": ["jdoe"]}]"#
            let first = try await Self.provision(json, on: app)
            #expect(first == [.created(invitations: 1)])
            // Each start reads the configuration again; an administrator added to the list later is not invited.
            #expect(try await Self.provision(#"[{"name": "Lab", "administrators": ["jdoe", "asmith"]}]"#, on: app) == [.provisioned])
            #expect(try await Self.provision(json, on: app) == [.provisioned])
            #expect(try await Self.count("groups", on: app) == 1)
            #expect(try await Self.invitations(on: app).map(\.identity) == ["jdoe"])
            #expect(try await TeamFixtures.auditRows(on: app.db).count == 2)
        }
    }

    /// Provisioning sets read committed itself, also where the database defaults to repeatable read.
    @Test(arguments: [false, true])
    func replicasThatStartTogetherCreateEachTeamOnce(repeatableReadDefault: Bool) async throws {
        try await TeamFixtures.withApp(teamInvitations: Self.accounts, repeatableReadDefault: repeatableReadDefault) { app in
            let json = #"[{"name": "Lab", "administrators": ["jdoe", "asmith"]}, {"name": "Sleep", "administrators": ["bchen"]}]"#
            async let first = Self.provision(json, on: app)
            async let second = Self.provision(json, on: app)
            let outcomes = try await [first, second]
            for index in 0..<2 {
                #expect(Set(outcomes.map { $0[index] }) == [.created(invitations: index == 0 ? 2 : 1), .provisioned])
            }
            #expect(try await Self.count("groups", on: app) == 2)
            #expect(try await Self.count("team_invitations", on: app) == 3)
            #expect(try await Self.count("initial_teams", on: app) == 2)
            #expect(try await TeamFixtures.auditRows(on: app.db).count == 5)
        }
    }

    @Test
    func aRenamedOrDeletedTeamIsNotCreatedAgain() async throws {
        try await TeamFixtures.withApp(teamInvitations: Self.accounts) { app in
            let json = #"[{"name": "Lab", "administrators": ["jdoe"]}, {"name": "Sleep", "administrators": ["bchen"]}]"#
            _ = try await Self.provision(json, on: app)
            // swiftlint:disable:next first_where - Fluent query builder, not a Sequence
            let lab = try #require(try await Group.query(on: app.db).filter(\.$name == "Lab").first())
            lab.name = "Renamed Lab"
            try await lab.update(on: app.db)
            // swiftlint:disable:next first_where - Fluent query builder, not a Sequence
            try await #require(try await Group.query(on: app.db).filter(\.$name == "Sleep").first()).delete(on: app.db)

            #expect(try await Self.provision(json, on: app) == [.provisioned, .provisioned])
            #expect(try await Group.query(on: app.db).all().map(\.name) == ["Renamed Lab"])
            #expect(try await Self.invitations(on: app).map(\.identity) == ["jdoe"])
        }
    }

    @Test
    func aTeamThatExistsBeforeIsRecordedAndLeftUnchanged() async throws {
        try await TeamFixtures.withApp(teamInvitations: Self.accounts) { app in
            let team = try await GroupFixtures.createGroup(on: app.db, name: "Lab").requireId()
            #expect(try await Self.provision(#"[{"name": "Lab", "administrators": ["jdoe"]}]"#, on: app) == [.existing])
            #expect(try await Self.count("team_invitations", on: app) == 0)
            #expect(try await Self.count("team_memberships", on: app) == 0)
            #expect(try await TeamFixtures.auditRows(on: app.db) == [
                .init(action: "team.initial.recorded", actor: "initial-teams", group: team, target: team, version: nil)
            ])
            // Renaming the team afterwards does not create a team with the configured name.
            // swiftlint:disable:next first_where - Fluent query builder, not a Sequence
            let lab = try #require(try await Group.query(on: app.db).filter(\.$name == "Lab").first())
            lab.name = "Renamed Lab"
            try await lab.update(on: app.db)
            #expect(try await Self.provision(#"[{"name": "Lab", "administrators": ["jdoe"]}]"#, on: app) == [.provisioned])
            #expect(try await Self.count("groups", on: app) == 1)
        }
    }

    @Test
    func theInvitedAdministratorJoinsAtFirstSignInAndIsNotInvitedAgain() async throws {
        try await TeamFixtures.withApp(teamInvitations: Self.accounts) { app in
            let json = #"[{"name": "Lab", "administrators": ["jdoe", "asmith"]}]"#
            _ = try await Self.provision(json, on: app)
            let jdoe = try await TeamFixtures.token("jdoe-subject", email: "jdoe@example.edu", person: .init(claims: ["preferred_username": "JDoe"]))
            let acceptance = try await TeamInvitationAcceptanceTests.accept(token: jdoe, app: app)
            #expect(acceptance.identity == "jdoe" && acceptance.accepted.map(\.role) == [.admin])
            let groups = try await app.sendRequest(.GET, "\(apiBasePath)/groups") { $0.bearerAuth(jdoe) }.content
                .decode([Components.Schemas.GroupResponse].self)
            #expect(groups.map(\.name) == ["Lab"] && groups.map(\.role) == [.admin])
            let sql = try #require(app.db as? any SQLDatabase)
            let initiator = try await sql.raw("SELECT initiator_subject FROM audit_events WHERE action = 'team.invitation.accepted'")
                .first()?
                .decode(column: "initiator_subject", as: String?.self)
            #expect(initiator == "initial-teams")

            // The new administrator revokes the other invitation and invites a colleague, who then removes them; a later
            // start undoes neither the revocation nor the removal.
            let team = try #require(groups.first.flatMap { UUID(uuidString: $0.id) })
            let pending = try await TeamInvitationTests.invitations(team, token: jdoe, app: app).content
                .decode(Components.Schemas.TeamInvitationPage.self)
            let asmith = try #require(pending.items.first { $0.identity == "asmith" })
            #expect(try await TeamInvitationTests.revoke(asmith.id, in: team, token: jdoe, app: app).status == .ok)
            #expect(try await TeamInvitationTests.invite("bchen", to: team, token: jdoe, app: app, role: .admin).status == .created)
            let bchen = try await TeamFixtures.token(
                "bchen-subject", email: "bchen@example.edu", person: .init(claims: ["preferred_username": "bchen"])
            )
            #expect(try await TeamInvitationAcceptanceTests.accept(token: bchen, app: app).accepted.count == 1)
            let membership = try await TeamFixtures.membership(of: "jdoe-subject", in: team, on: app.db)
            #expect(try await TeamMemberTests.remove(membership, from: team, token: bchen, app: app).status == .ok)

            #expect(try await Self.provision(json, on: app) == [.provisioned])
            #expect(try await TeamInvitationAcceptanceTests.accept(token: jdoe, app: app).accepted.isEmpty)
            #expect(try await TeamAuthority.isMember(.init(issuer: TestApp.researcherIssuer, subject: "jdoe-subject"), on: app.db) == false)
            let all = try await Self.invitations(on: app)
            #expect(all.map(\.identity) == ["asmith", "bchen", "jdoe"])
        }
    }

    @Test
    func onlyAServingStartReadsTheList() throws {
        let invalid = ["INITIAL_TEAMS": "not json"]
        for command in ["migrate", "revert", "cleanup-artifacts"] {
            let environment = Environment(name: "testing", arguments: ["TroveServer", command])
            #expect(try InitialTeams.configured(for: environment, invitations: #require(Self.accounts), variables: invalid) == nil)
        }
        let serving = Environment(name: "testing", arguments: ["TroveServer", "serve"])
        #expect(throws: InitialTeams.Failure.self) {
            try InitialTeams.configured(for: serving, invitations: #require(Self.accounts), variables: invalid)
        }
        let json = #"[{"name": "Lab", "administrators": ["jdoe"]}]"#
        let configured = try InitialTeams.configured(for: serving, invitations: #require(Self.accounts), variables: ["INITIAL_TEAMS": json])
        #expect(configured?.teams.map(\.name) == ["Lab"])
    }

    @Test
    func theServerStartProvisionsTheConfiguredTeams() async throws {
        try await TeamFixtures.withApp(teamInvitations: Self.accounts) { app in
            let audit = try AuditConfiguration(applicationRevision: "test-revision")
            let teams = try Self.teams(#"[{"name": "Lab", "administrators": ["jdoe"]}]"#)
            try await configureTeams(for: app, initialTeams: teams, ephemeral: false, keycloak: nil, audit: audit)
            try await configureTeams(for: app, initialTeams: teams, ephemeral: false, keycloak: nil, audit: audit)
            try await configureTeams(for: app, initialTeams: nil, ephemeral: false, keycloak: nil, audit: audit)
            #expect(try await Group.query(on: app.db).all().map(\.name) == ["Lab"])
            #expect(try await Self.invitations(on: app).map(\.identity) == ["jdoe"])
            let sql = try #require(app.db as? any SQLDatabase)
            let revisions = try await sql.raw("SELECT application_revision FROM audit_events")
                .all(decodingColumn: "application_revision", as: String?.self)
            #expect(revisions == ["test-revision", "test-revision"])
        }
    }

    @Test
    func anUnsetOrEmptyValueNamesNoTeam() throws {
        let invitations = try #require(Self.accounts)
        #expect(try InitialTeams.configured(invitations: invitations, environment: [:]) == nil)
        #expect(try InitialTeams.configured(invitations: invitations, environment: ["INITIAL_TEAMS": ""]) == nil)
        let configured = try #require(try InitialTeams.configured(invitations: invitations, environment: ["INITIAL_TEAMS": "[]"]))
        #expect(configured.teams.isEmpty)
        // OpenTofu's jsonencode escapes some characters of names, such as &.
        let escaped = try #require(try InitialTeams.configured(
            invitations: invitations, environment: ["INITIAL_TEAMS": #"[{"administrators":["jdoe"],"name":"R\u0026D"}]"#]
        ))
        #expect(escaped.teams == [.init(name: "R&D", administrators: ["jdoe"])])
    }

    @Test
    func emailDeploymentsNameEmailAddressesInTheirDomains() throws {
        let emails = try TeamInvitationSettings(allowedDomains: ["example.com"])
        let teams = try Self.teams(#"[{"name": "Lab", "administrators": ["Jane@Example.com"]}]"#, invitations: emails)
        #expect(teams.kind == .email && teams.teams == [.init(name: "Lab", administrators: ["jane@example.com"])])
        #expect(throws: InitialTeams.Failure.self) {
            try Self.teams(#"[{"name": "Lab", "administrators": ["jane"]}]"#, invitations: emails)
        }
        #expect(throws: InitialTeams.Failure.self) {
            try Self.teams(#"[{"name": "Lab", "administrators": ["jane@example.org"]}]"#, invitations: emails)
        }
        // Without a domain list, any email address is accepted, as the deployment names it.
        let open = try Self.teams(#"[{"name": "Lab", "administrators": ["jane@example.org"]}]"#, invitations: TeamInvitationSettings())
        #expect(open.teams.first?.administrators == ["jane@example.org"])
    }

    @Test(arguments: [
        #"{"name": "Lab", "administrators": ["jdoe"]}"#,
        #"[{"name": "Lab"}]"#,
        #"[{"name": "Lab", "administrators": ["jdoe"], "role": "admin"}]"#,
        #"[{"name": "Lab", "name": "Other", "administrators": ["jdoe"]}]"#,
        #"[{"name": "", "administrators": ["jdoe"]}]"#,
        #"[{"name": "A/B", "administrators": ["jdoe"]}]"#,
        #"[{"name": "Lab", "administrators": ["jdoe"]}, {"name": " Lab", "administrators": ["asmith"]}]"#,
        #"[{"name": "Café", "administrators": ["jdoe"]}, {"name": "Café", "administrators": ["asmith"]}]"#,
        #"[{"name": "Lab", "administrators": []}]"#,
        #"[{"name": "Lab", "administrators": ["jdoe", "JDOE"]}]"#,
        #"[{"name": "Lab", "administrators": ["j doe"]}]"#,
        #"[{"name": "Lab", "administrators": ["jdöe"]}]"#,
        #"[{"name": "Lab", "administrators": ["jdoe@example.org"]}]"#,
        #"[{"name": "Lab", "administrators": [1]}]"#,
        "not json"
    ])
    func invalidConfigurationsPreventStartup(json: String) {
        #expect(throws: InitialTeams.Failure.self) { try Self.teams(json) }
    }

    @Test
    func theListIsBounded() throws {
        let administrators = (0...InitialTeams.maximumAdministrators).map { "\"admin\($0)\"" }.joined(separator: ",")
        #expect(throws: InitialTeams.Failure.self) { try Self.teams(#"[{"name": "Lab", "administrators": [\#(administrators)]}]"#) }
        let teams = (0...InitialTeams.maximumTeams).map { #"{"name": "Lab \#($0)", "administrators": ["jdoe"]}"# }.joined(separator: ",")
        #expect(throws: InitialTeams.Failure.self) { try Self.teams("[\(teams)]") }
    }
}
