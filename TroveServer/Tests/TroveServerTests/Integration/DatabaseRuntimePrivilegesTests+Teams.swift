//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Fluent
import FluentPostgresDriver
import Foundation
import SQLKit
import Testing
@testable import TroveServer


/// Team memberships, invitations and study grants are never deleted; the runtime changes only named columns.
/// People recorded at sign-in are refreshed at each sign-in, and the runtime may delete their rows.
extension DatabaseRuntimePrivilegesTests {
    /// The grants of `grant-runtime.sql` for the team tables.
    static func grantTeams(role: String, on sql: any SQLDatabase) async throws {
        try await sql.raw("""
            GRANT SELECT, INSERT ON public.team_memberships, public.team_invitations, public.study_grants TO \(ident: role)
            """)
            .run()
        try await sql.raw("GRANT UPDATE (revoked_at, revoked_by_issuer, revoked_by_subject) ON public.study_grants TO \(ident: role)").run()
        try await sql.raw("""
            GRANT UPDATE (role, updated_at, version, removed_at, removed_by_issuer, removed_by_subject) ON public.team_memberships TO \(ident: role)
            """)
            .run()
        try await sql.raw("""
            GRANT UPDATE (revoked_at, revoked_by_issuer, revoked_by_subject, accepted_at, accepted_issuer, accepted_subject, membership_id)
                ON public.team_invitations TO \(ident: role)
            """)
            .run()
        try await sql.raw("GRANT SELECT, INSERT ON public.initial_teams TO \(ident: role)").run()
        try await sql.raw("GRANT SELECT, INSERT, DELETE ON public.researcher_identities TO \(ident: role)").run()
        try await sql.raw("""
            GRANT UPDATE (identity_kind, identity, email, display_name, last_seen_at) ON public.researcher_identities TO \(ident: role)
            """)
            .run()
    }

    private static func insertTeamRows(group: UUID, study: UUID, membership: UUID, on sql: any SQLDatabase) async throws {
        try await sql.raw("""
            INSERT INTO team_memberships (id, group_id, member_issuer, member_subject, role, created_at, updated_at)
            VALUES (\(bind: membership), \(bind: group), 'https://issuer.example', 'member', 'researcher',
                CURRENT_TIMESTAMP, CURRENT_TIMESTAMP)
            """)
            .run()
        try await sql.raw("""
            INSERT INTO team_invitations (id, group_id, identity_kind, identity, role, created_by_issuer, created_by_subject,
                created_at, expires_at)
            VALUES (\(bind: UUID()), \(bind: group), 'account', 'jdoe', 'admin', 'https://issuer.example', 'admin',
                CURRENT_TIMESTAMP, CURRENT_TIMESTAMP + INTERVAL '1 day')
            """)
            .run()
        try await sql.raw("""
            INSERT INTO researcher_identities (issuer, subject, identity_kind, identity, first_seen_at, last_seen_at)
            VALUES ('https://issuer.example', 'member', 'account', 'jdoe', CURRENT_TIMESTAMP, CURRENT_TIMESTAMP)
            """)
            .run()
        try await sql.raw("""
            INSERT INTO study_grants (id, study_id, group_id, membership_id, kind, granted_at, granted_by_issuer, granted_by_subject)
            VALUES (\(bind: UUID()), \(bind: study), \(bind: group), \(bind: membership), 'data-reader', CURRENT_TIMESTAMP,
                'https://issuer.example', 'admin')
            """)
            .run()
    }

    @Test
    func runtimeWritesTeamRowsThroughTheirNamedColumns() async throws {
        try await Self.withRuntime { fixture in
            try await DatabaseRuntimePrivileges.validate(on: fixture.database)
            let sql = try #require(fixture.database as? any SQLDatabase)
            let group = try await GroupFixtures.createGroup(on: fixture.database).requireId()
            let study = try await StudyFixtures.createStudy(on: fixture.database, groupId: group).requireId()
            let membership = UUID()
            try await Self.insertTeamRows(group: group, study: study, membership: membership, on: sql)
            try await sql.raw("""
                UPDATE team_memberships SET version = version + 1, role = 'admin', updated_at = CURRENT_TIMESTAMP WHERE id = \(bind: membership)
                """)
                .run()
            try await sql.raw("""
                UPDATE team_invitations SET revoked_at = CURRENT_TIMESTAMP, revoked_by_issuer = 'https://issuer.example',
                    revoked_by_subject = 'admin'
                """)
                .run()
            try await sql.raw("""
                UPDATE study_grants SET revoked_at = CURRENT_TIMESTAMP, revoked_by_issuer = 'https://issuer.example',
                    revoked_by_subject = 'admin'
                """)
                .run()
            try await sql.raw("UPDATE researcher_identities SET last_seen_at = CURRENT_TIMESTAMP").run()
            try await sql.raw("DELETE FROM researcher_identities").run()
            for statement in [
                "UPDATE team_memberships SET group_id = group_id WHERE false", "UPDATE team_memberships SET member_subject = member_subject",
                "DELETE FROM team_memberships WHERE false", "TRUNCATE team_memberships",
                "UPDATE team_invitations SET identity = identity WHERE false", "UPDATE team_invitations SET role = role WHERE false",
                "DELETE FROM team_invitations WHERE false", "TRUNCATE team_invitations",
                "UPDATE researcher_identities SET subject = subject WHERE false", "TRUNCATE researcher_identities",
                "UPDATE study_grants SET kind = kind WHERE false", "UPDATE study_grants SET membership_id = membership_id WHERE false",
                "DELETE FROM study_grants WHERE false", "TRUNCATE study_grants"
            ] {
                await #expect {
                    try await sql.raw(SQLQueryString(statement)).run()
                } throws: { ($0 as? PSQLError)?.serverInfo?[.sqlState] == "42501" }
            }
        }
    }

    @Test
    func runtimeRecordsInitialTeamsOnce() async throws {
        try await Self.withRuntime { fixture in
            try await DatabaseRuntimePrivileges.validate(on: fixture.database)
            let sql = try #require(fixture.database as? any SQLDatabase)
            try await sql.raw("INSERT INTO initial_teams (name, provisioned_at) VALUES ('Lab', CURRENT_TIMESTAMP)").run()
            #expect(try await sql.raw("SELECT name FROM initial_teams").all().count == 1)
            for statement in ["UPDATE initial_teams SET name = name", "DELETE FROM initial_teams", "TRUNCATE initial_teams"] {
                await #expect {
                    try await sql.raw(SQLQueryString(statement)).run()
                } throws: { ($0 as? PSQLError)?.serverInfo?[.sqlState] == "42501" }
            }
        }
    }

    @Test
    func runtimeCreatesAndRenamesTeams() async throws {
        try await Self.withRuntime { fixture in
            let app = fixture.runtimeApp
            try await configureServices(
                for: app,
                storageProvider: InMemoryObjectStorageProvider(),
                validator: FHIRValidationClient(application: app),
                sourceKeyring: TestApp.sourceKeyring(),
                grantorAuthority: TeamFixtures.liveAccounts,
                platformAdministration: TeamFixtures.platform
            )
            let groups = app.grove[GroupService.self]
            let context = TeamFixtures.context(TeamFixtures.platformAdministrator, roles: [TeamFixtures.platformAdminRole])
            let team = try await AuthContext.$current.withValue(context) {
                let created = try await groups.createTeam(name: "Runtime Lab", icon: nil)
                return try await groups.updateTeam(id: created.requireId(), name: "Renamed Lab", icon: "flask-conical")
            }
            let id = try team.requireId()
            let stored = try #require(try await Group.find(id, on: fixture.operatorDatabase))
            #expect(stored.name == "Renamed Lab")
            #expect(stored.icon == "flask-conical")
            let actor = TeamFixtures.platformAdministrator
            let settings = #"{"icon":{"from":"tree-pine","to":"flask-conical"},"name":{"from":"Runtime Lab","to":"Renamed Lab"}}"#
            #expect(try await TeamFixtures.auditRows(on: fixture.operatorDatabase) == [
                .init(action: "team.created", actor: actor, group: id, target: id, version: nil),
                .init(action: "team.settings.changed", actor: actor, group: id, target: id, version: settings)
            ])
        }
    }

    @Test
    func runtimeManagesMembersAndStudyGrants() async throws {
        try await Self.withRuntime { fixture in
            let app = fixture.runtimeApp
            try await configureServices(
                for: app,
                storageProvider: InMemoryObjectStorageProvider(),
                validator: FHIRValidationClient(application: app),
                sourceKeyring: TestApp.sourceKeyring(),
                grantorAuthority: TeamFixtures.liveAccounts,
                platformAdministration: TeamFixtures.platform
            )
            try await TeamFixtures.assign(["/Lab/admin"], to: "administrator")
            try await TeamFixtures.assign(["/Lab/researcher", "/Lab/data-reader"], to: "member")
            try await TeamFixtures.assign(["/Lab/researcher"], to: "investigator")
            let operatorDatabase = fixture.operatorDatabase
            let team = try await GroupFixtures.createGroup(on: operatorDatabase, name: "Lab").requireId()
            let study = try await StudyFixtures.createStudy(on: operatorDatabase, groupId: team).requireId()
            let member = try await TeamFixtures.membership(of: "member", in: team, on: operatorDatabase)
            let investigator = try await TeamFixtures.membership(of: "investigator", in: team, on: operatorDatabase)
            try await TeamFixtures.invite("member", identity: "member@example.com", to: team, on: operatorDatabase)
            let groups = app.grove[GroupService.self]
            try await AuthContext.$current.withValue(TeamFixtures.context("administrator")) {
                _ = try await groups.listMembers(groupID: team, after: nil, limit: 50)
                _ = try await groups.setMemberRole(groupID: team, membershipID: investigator, role: .admin, expectedVersion: 1)
                let tag = try await groups.listStudyAccess(studyID: study).tag
                let named = try await groups.grantStudyAccess(
                    studyID: study, membershipID: investigator, kind: .principalInvestigator, expectedPI: tag
                )
                _ = try await groups.revokeStudyAccess(studyID: study, grantID: named.grant.id)
                _ = try await groups.removeMember(groupID: team, membershipID: member)
            }
            #expect(try await StudyAccessRepository.active(study: study, on: operatorDatabase).isEmpty)
            let actions = try await TeamFixtures.auditRows(on: operatorDatabase).map(\.action)
            #expect(actions == ["team.member.role.changed", "team.invitation.revoked", "team.member.removed"])
            #expect(try await TeamFixtures.studyAuditRows(on: operatorDatabase).count == 3)
        }
    }

    @Test
    func runtimeInvitesAcceptsAndRecordsPeople() async throws {
        try await Self.withRuntime { fixture in
            let app = fixture.runtimeApp
            try await configureServices(
                for: app,
                storageProvider: InMemoryObjectStorageProvider(),
                validator: FHIRValidationClient(application: app),
                sourceKeyring: TestApp.sourceKeyring(),
                grantorAuthority: TeamFixtures.liveAccounts,
                platformAdministration: TeamFixtures.platform,
                teamInvitations: TeamInvitationTests.emailDomains
            )
            try await TeamFixtures.assign(["/Lab/admin"], to: "administrator")
            let team = try await GroupFixtures.createGroup(on: fixture.operatorDatabase, name: "Lab").requireId()
            let groups = app.grove[GroupService.self]
            let jane = TeamFixtures.verified("jane", email: "jane@example.com", name: "Jane Doe")
            try await AuthContext.$current.withValue(TeamFixtures.context("administrator")) {
                let revoked = try await groups.createInvitation(groupID: team, identity: "joe@example.com", role: .admin, expiresAt: nil)
                _ = try await groups.revokeInvitation(groupID: team, invitationID: revoked.id)
                _ = try await groups.createInvitation(groupID: team, identity: "jane@example.com", role: .researcher, expiresAt: nil)
                _ = try await groups.listInvitations(groupID: team, all: true, before: nil, limit: 50)
            }
            let acceptance = try await AuthContext.$current.withValue(jane) { try await groups.acceptInvitations() }
            #expect(acceptance.accepted.count == 1)
            let people = try await AuthContext.$current.withValue(TeamFixtures.context("administrator")) {
                try await groups.invitationCandidates(groupID: team, query: "jane")
            }
            #expect(people.people.map(\.displayName) == ["Jane Doe"])
            try await ResearcherIdentityRepository.purge(on: fixture.database, now: Date().addingTimeInterval(400 * 86_400))
            #expect(try await ResearcherIdentityRepository.isKnown("jane@example.com", kind: .email, on: fixture.operatorDatabase) == false)
            let actions = try await TeamFixtures.auditRows(on: fixture.operatorDatabase).map(\.action)
            #expect(actions == ["team.invitation.created", "team.invitation.revoked", "team.invitation.created", "team.invitation.accepted"])
        }
    }

    @Test
    func runtimeAuditsAndLimitsDirectorySearches() async throws {
        try await Self.withRuntime { fixture in
            let app = fixture.runtimeApp
            let directory = DirectoryLookupTests.FixedDirectory(people: [.init(identity: "jane@example.com", displayName: "Jane Doe", email: nil)])
            try await configureServices(
                for: app,
                storageProvider: InMemoryObjectStorageProvider(),
                validator: FHIRValidationClient(application: app),
                sourceKeyring: TestApp.sourceKeyring(),
                grantorAuthority: TeamFixtures.liveAccounts,
                platformAdministration: TeamFixtures.platform,
                teamInvitations: TeamInvitationTests.emailDomains,
                directory: DirectoryService(directory: directory)
            )
            try await TeamFixtures.assign(["/Lab/admin"], to: "administrator")
            let team = try await GroupFixtures.createGroup(on: fixture.operatorDatabase, name: "Lab").requireId()
            let groups = app.grove[GroupService.self]
            try await AuthContext.$current.withValue(TeamFixtures.context("administrator")) {
                let found = try await groups.invitationCandidates(groupID: team, query: "jane")
                #expect(found.people.map(\.identity) == ["jane@example.com"] && found.directory == .available)
                let checked = try await groups.lookUpInvitationIdentity(groupID: team, identity: "jane@example.com")
                #expect(checked.person?.displayName == "Jane Doe")
            }
            let actions = try await TeamFixtures.auditRows(on: fixture.operatorDatabase).map { "\($0.action):\($0.version ?? "")" }
            #expect(actions == ["team.directory.searched:search", "team.directory.searched:lookup"])
        }
    }

    @Test
    func runtimeDeletesADraftStudyWithItsGrants() async throws {
        try await Self.withRuntime { fixture in
            let sql = try #require(fixture.database as? any SQLDatabase)
            let group = try await GroupFixtures.createGroup(on: fixture.database).requireId()
            let study = try await StudyFixtures.createStudy(on: fixture.database, groupId: group).requireId()
            try await Self.insertTeamRows(group: group, study: study, membership: UUID(), on: sql)
            // The runtime cannot delete grants directly; the reference from the study removes them.
            try await sql.raw("DELETE FROM studies WHERE id = \(bind: study)").run()
            let remaining = try await sql.raw("SELECT count(*) AS count FROM study_grants").first()?.decode(column: "count", as: Int.self)
            #expect(remaining == 0)
        }
    }

    @Test(arguments: [
        ("UPDATE ON public.team_memberships", false), ("UPDATE (group_id) ON public.team_memberships", false),
        ("UPDATE (member_subject) ON public.team_memberships", false), ("DELETE ON public.team_memberships", false),
        ("TRUNCATE ON public.team_memberships", false), ("UPDATE ON public.team_invitations", false),
        ("UPDATE (identity) ON public.team_invitations", false), ("UPDATE (role) ON public.team_invitations", false),
        ("DELETE ON public.team_invitations", false), ("UPDATE ON public.researcher_identities", false),
        ("UPDATE (subject) ON public.researcher_identities", false), ("TRUNCATE ON public.researcher_identities", false),
        ("INSERT ON public.team_memberships", true), ("UPDATE (role) ON public.team_memberships", true),
        ("UPDATE (accepted_at) ON public.team_invitations", true), ("DELETE ON public.researcher_identities", true),
        ("UPDATE (kind) ON public.study_grants", false), ("UPDATE (membership_id) ON public.study_grants", false),
        ("DELETE ON public.study_grants", false), ("INSERT ON public.study_grants", true),
        ("UPDATE (revoked_at) ON public.study_grants", true), ("UPDATE (name) ON public.initial_teams", false),
        ("DELETE ON public.initial_teams", false), ("INSERT ON public.initial_teams", true)
    ])
    func excessiveTeamPrivilegesAreRejected(grant: String, delegated: Bool) async throws {
        try await Self.withRuntime { fixture in
            let option = delegated ? " WITH GRANT OPTION" : ""
            try await fixture.admin.raw("GRANT \(unsafeRaw: grant) TO \(ident: fixture.role)\(unsafeRaw: option)").run()
            await Self.expectRejected(on: fixture.database)
        }
    }

    @Test(arguments: ["SELECT", "INSERT"], ["team_memberships", "team_invitations", "researcher_identities", "study_grants", "initial_teams"])
    func missingTeamPrivilegesAreRejected(privilege: String, table: String) async throws {
        try await Self.withRuntime { fixture in
            try await fixture.admin.raw("REVOKE \(unsafeRaw: privilege) ON public.\(ident: table) FROM \(ident: fixture.role)").run()
            await Self.expectRejected(on: fixture.database)
        }
    }

    @Test(arguments: [
        "public.team_memberships", "public.team_invitations", "public.researcher_identities", "public.study_grants", "public.initial_teams"
    ])
    func absentTeamTablesFailClosed(table: String) async throws {
        try await Self.withRuntime { fixture in
            try await fixture.admin.raw("ALTER TABLE \(unsafeRaw: table) RENAME TO runtime_test_hidden").run()
            await Self.expectRejected(on: fixture.database)
            let parts = table.split(separator: ".").map(String.init)
            try await fixture.admin.raw("ALTER TABLE \(ident: parts[0]).runtime_test_hidden RENAME TO \(ident: parts[1])").run()
        }
    }

    @Test(arguments: ["team_memberships", "team_invitations", "study_grants"])
    func disabledOrExecutableTeamGuardsAreRejected(table: String) async throws {
        try await Self.withRuntime { fixture in
            let trigger = "\(table)_update_guard"
            try await fixture.admin.raw("ALTER TABLE public.\(ident: table) DISABLE TRIGGER \(ident: trigger)").run()
            await Self.expectRejected(on: fixture.database)
            try await fixture.admin.raw("ALTER TABLE public.\(ident: table) ENABLE TRIGGER \(ident: trigger)").run()
            try await DatabaseRuntimePrivileges.validate(on: fixture.database)
            try await fixture.admin.raw("GRANT EXECUTE ON FUNCTION public.\(ident: "trove_guard_\(table)_update")() TO \(ident: fixture.role)").run()
            await Self.expectRejected(on: fixture.database)
        }
    }

    @Test
    func cleanupLoginHasNoTeamAccess() async throws {
        try await Self.withRuntime(mode: .cleanup) { fixture in
            try await DatabaseRuntimePrivileges.validate(on: fixture.database, mode: .cleanup)
            try await fixture.admin.raw("GRANT DELETE ON public.researcher_identities TO \(ident: fixture.role)").run()
            await Self.expectRejected(on: fixture.database, mode: .cleanup)
        }
    }
}
