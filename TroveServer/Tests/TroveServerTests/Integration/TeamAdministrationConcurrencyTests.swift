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


/// Team administration on PostgreSQL with repeatable read as the database default: the team lock serializes writers,
/// and each writer reads the rows committed while it waited.
@Suite(.enabled(if: Environment.get("TROVE_TEST_POSTGRES_PORT") != nil, "Requires PostgreSQL lock waits"))
struct TeamAdministrationConcurrencyTests {
    private static let platform = TeamFixtures.context(TeamFixtures.platformAdministrator, roles: [TeamFixtures.platformAdminRole])
    private static let jane = TeamFixtures.verified("jane", email: "jane@example.com")

    private static func prepare(_ subject: String, team: UUID, app: Application) async throws -> TeamAdministrationAccess {
        try await AuthContext.$current.withValue(TeamFixtures.context(subject)) {
            try await app.grove[AuthorizationService.self].prepareTeamAdministration(groupID: team)
        }
    }

    private static func authorize(_ access: TeamAdministrationAccess, app: Application) async throws -> TeamAdministration {
        try await app.db.transaction { transaction in
            try await app.grove[AuthorizationService.self].authorizeTeamAdministration(access, on: transaction)
        }
    }

    /// Whether another transaction waits for a lock that this connection's transaction holds, within five seconds.
    private static func blocksAnotherTransaction(on sql: any SQLDatabase) async throws -> Bool {
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            let blocked = try await sql.raw("""
                SELECT 1 FROM pg_locks WHERE NOT granted AND pg_backend_pid() = ANY(pg_blocking_pids(pid))
                """)
                .first()
            if blocked != nil {
                return true
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        return false
    }

    private static func status<Value>(_ operation: @Sendable () async throws -> Value) async -> Int {
        do {
            _ = try await operation()
            return 201
        } catch let error as ServerError {
            return error.status.code
        } catch {
            return 500
        }
    }

    /// Runs the operations at the same time as `context` and returns the status of each: 201 for success.
    private static func concurrently(as context: AuthContext, _ operations: [@Sendable () async throws -> Void]) async -> [Int] {
        await concurrently(operations.map { (context, $0) })
    }

    /// Runs each operation as its context at the same time and returns the status of each, sorted: 201 for success.
    private static func concurrently(_ operations: [(AuthContext, @Sendable () async throws -> Void)]) async -> [Int] {
        await withTaskGroup(of: Int.self) { tasks in
            for (context, operation) in operations {
                tasks.addTask {
                    await Self.status { try await AuthContext.$current.withValue(context) { try await operation() } }
                }
            }
            return await tasks.reduce(into: []) { $0.append($1) }.sorted()
        }
    }

    /// Creates one team per name at the same time and returns the status of each creation.
    private static func createConcurrently(_ names: [String], groups: GroupService) async -> [Int] {
        await withTaskGroup(of: Int.self) { tasks in
            for name in names {
                tasks.addTask {
                    await Self.status {
                        try await AuthContext.$current.withValue(Self.platform) { try await groups.createTeam(name: name, icon: nil) }
                    }
                }
            }
            return await tasks.reduce(into: []) { $0.append($1) }
        }
    }

    @Test
    func aDemotionCommittedWhileWaitingForTheTeamLockEndsTheAdministration() async throws {
        try await TeamFixtures.withApp(repeatableReadDefault: true) { app in
            try await TeamFixtures.assign(["/Lab/admin"], to: "administrator")
            let team = try await GroupFixtures.createGroup(on: app.db, name: "Lab").requireId()
            let access = try await Self.prepare("administrator", team: team, app: app)
            let (waiting, blocked) = try await app.db.transaction { held -> (Task<TeamAdministration, any Error>, Bool) in
                // This connection stays pinned to the transaction that holds the team lock.
                guard let sql = held as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
                try await sql.raw("SET TRANSACTION ISOLATION LEVEL READ COMMITTED").run()
                guard try await TeamRows.lock(team, on: held) != nil else { throw ServerError.unexpectedError }
                try await TeamFixtures.changeRole(in: team, to: .researcher, on: held, of: "administrator")
                let waiting = Task { try await Self.authorize(access, app: app) }
                return (waiting, try await Self.blocksAnotherTransaction(on: sql))
            }
            #expect(blocked, "The administration waits for the team lock")
            await #expect { _ = try await waiting.value } throws: { ($0 as? ServerError)?.status == .forbidden }
        }
    }

    @Test
    func concurrentCreationsOfOneNameInTwoNormalizationFormsCreateOneTeam() async throws {
        try await TeamFixtures.withApp(repeatableReadDefault: true) { app in
            let statuses = await Self.createConcurrently(["Caf\u{00E9}", "Cafe\u{0301}"], groups: app.grove[GroupService.self])
            #expect(statuses.sorted() == [201, 409])
            let teams = try await Group.query(on: app.db).count()
            #expect(teams == 1)
            #expect(try await TeamFixtures.auditRows(on: app.db).map(\.action) == ["team.created"])
        }
    }

    @Test
    func administrationSucceedsUnderTheRepeatableReadDefault() async throws {
        try await TeamFixtures.withApp(repeatableReadDefault: true) { app in
            try await TeamFixtures.assign(["/Lab/admin"], to: "administrator")
            let team = try await GroupFixtures.createGroup(on: app.db, name: "Lab").requireId()
            let administration = try await Self.authorize(Self.prepare("administrator", team: team, app: app), app: app)
            #expect(administration.actor.actor.subject == "administrator")
            let platform = try await AuthContext.$current.withValue(Self.platform) {
                try await app.grove[AuthorizationService.self].prepareTeamAdministration(groupID: team, platformOnly: true)
            }
            #expect(try await Self.authorize(platform, app: app).isPlatformAdministrator)
        }
    }

    @Test
    func concurrentRemovalsOfTheLastTwoAdministratorsLeaveOne() async throws {
        try await TeamFixtures.withApp(repeatableReadDefault: true) { app in
            try await TeamFixtures.assign(["/Lab/admin"], to: "first")
            try await TeamFixtures.assign(["/Lab/admin"], to: "second")
            let team = try await GroupFixtures.createGroup(on: app.db, name: "Lab").requireId()
            let groups = app.grove[GroupService.self]
            var removals: [@Sendable () async throws -> Void] = []
            for subject in ["first", "second"] {
                let membership = try await TeamFixtures.membership(of: subject, in: team, on: app.db)
                removals.append { _ = try await groups.removeMember(groupID: team, membershipID: membership) }
            }
            #expect(await Self.concurrently(as: Self.platform, removals) == [201, 409])
            let remaining = try await TeamMembershipRepository.activePage(group: team, after: nil, limit: 10, on: app.db)
            #expect(remaining.map(\.role) == [.admin])
            #expect(try await TeamFixtures.auditRows(on: app.db).map(\.action) == ["team.member.removed"])
        }
    }

    @Test
    func concurrentNamingOfPrincipalInvestigatorsLeavesOne() async throws {
        try await TeamFixtures.withApp(repeatableReadDefault: true) { app in
            try await TeamFixtures.assign(["/Lab/admin"], to: "administrator")
            try await TeamFixtures.assign(["/Lab/researcher"], to: "first")
            try await TeamFixtures.assign(["/Lab/researcher"], to: "second")
            let team = try await GroupFixtures.createGroup(on: app.db, name: "Lab").requireId()
            let study = try await StudyFixtures.createStudy(on: app.db, groupId: team).requireId()
            let groups = app.grove[GroupService.self]
            var namings: [@Sendable () async throws -> Void] = []
            for subject in ["first", "second"] {
                let membership = try await TeamFixtures.membership(of: subject, in: team, on: app.db)
                namings.append { _ = try await groups.grantStudyAccess(studyID: study, membershipID: membership, kind: .principalInvestigator) }
            }
            #expect(await Self.concurrently(as: TeamFixtures.context("administrator"), namings) == [201, 201])
            let active = try await StudyAccessRepository.active(study: study, on: app.db)
            #expect(active.map(\.kind) == [.principalInvestigator])
            let events = try await TeamFixtures.studyAuditRows(on: app.db).map(\.action).sorted()
            #expect(events == ["study.access.granted", "study.access.granted", "study.access.revoked"])
        }
    }

    @Test
    func aGrantRacingTheRemovalOfItsMembershipLeavesNoActiveGrant() async throws {
        try await TeamFixtures.withApp(repeatableReadDefault: true) { app in
            try await TeamFixtures.assign(["/Lab/admin"], to: "administrator")
            try await TeamFixtures.assign(["/Lab/researcher"], to: "member")
            let team = try await GroupFixtures.createGroup(on: app.db, name: "Lab").requireId()
            let study = try await StudyFixtures.createStudy(on: app.db, groupId: team).requireId()
            let membership = try await TeamFixtures.membership(of: "member", in: team, on: app.db)
            let groups = app.grove[GroupService.self]
            let statuses = await Self.concurrently(as: TeamFixtures.context("administrator"), [
                { _ = try await groups.grantStudyAccess(studyID: study, membershipID: membership, kind: .dataReader) },
                { _ = try await groups.removeMember(groupID: team, membershipID: membership) }
            ])
            // The removal always succeeds; the grant succeeds when it comes first and is refused with 409 otherwise.
            #expect(statuses == [201, 201] || statuses == [201, 409])
            #expect(try await StudyAccessRepository.active(study: study, on: app.db).isEmpty)
        }
    }

    /// Draft validation locks the study row and then inserts a row that references the team, which takes KEY SHARE on
    /// the team row. A grant that holds the team row and waits for the study row must not block it.
    @Test
    func aGrantWaitingForTheStudyDoesNotBlockAStudyWriterThatReferencesTheTeam() async throws {
        try await TeamFixtures.withApp(repeatableReadDefault: true) { app in
            try await TeamFixtures.assign(["/Lab/admin"], to: "administrator")
            try await TeamFixtures.assign(["/Lab/researcher"], to: "member")
            let team = try await GroupFixtures.createGroup(on: app.db, name: "Lab").requireId()
            let study = try await StudyFixtures.createStudy(on: app.db, groupId: team).requireId()
            let membership = try await TeamFixtures.membership(of: "member", in: team, on: app.db)
            let groups = app.grove[GroupService.self]
            let (waiting, blocked) = try await app.db.transaction { held -> (Task<Int, Never>, Bool) in
                guard let sql = held as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
                try await sql.raw("SET TRANSACTION ISOLATION LEVEL READ COMMITTED").run()
                try await sql.raw("SELECT id FROM studies WHERE id = \(bind: study) FOR UPDATE").run()
                let waiting = Task {
                    await Self.status {
                        try await AuthContext.$current.withValue(TeamFixtures.context("administrator")) {
                            try await groups.grantStudyAccess(studyID: study, membershipID: membership, kind: .dataReader)
                        }
                    }
                }
                let blocked = try await Self.blocksAnotherTransaction(on: sql)
                // The lock that a foreign-key check from this transaction takes on the team row.
                try await sql.raw("SET LOCAL lock_timeout = '2s'").run()
                try await sql.raw("SELECT id FROM groups WHERE id = \(bind: team) FOR KEY SHARE").run()
                return (waiting, blocked)
            }
            #expect(blocked, "The grant waits for the study row")
            #expect(await waiting.value == 201)
        }
    }

    @Test
    func anAcceptanceRacingARevocationEndsInOneOfThem() async throws {
        try await TeamFixtures.withApp(teamInvitations: TeamInvitationTests.emailDomains, repeatableReadDefault: true) { app in
            let team = try await GroupFixtures.createGroup(on: app.db, name: "Lab").requireId()
            let invitation = try await TeamFixtures.invite("inviter", identity: "jane@example.com", to: team, on: app.db)
            let groups = app.grove[GroupService.self]
            let statuses = await Self.concurrently([
                (Self.jane, { @Sendable in _ = try await groups.acceptInvitations() }),
                (Self.platform, { @Sendable in _ = try await groups.revokeInvitation(groupID: team, invitationID: invitation) })
            ])
            let jane = AuditActor(issuer: TestApp.researcherIssuer, subject: "jane")
            let member = try await TeamAuthority.isMember(jane, on: app.db)
            let stored = try #require(try await TeamInvitationRepository.find(invitation, in: team, on: app.db))
            // Either the acceptance came first and the revocation is refused, or the revocation came first and the
            // acceptance finds nothing pending.
            #expect((member && stored.acceptedAt != nil && statuses == [201, 409]) || (!member && stored.revokedAt != nil && statuses == [201, 201]))
        }
    }

    @Test
    func anAcceptanceRacingTheRemovalOfTheMemberLeavesNoMembership() async throws {
        try await TeamFixtures.withApp(teamInvitations: TeamInvitationTests.emailDomains, repeatableReadDefault: true) { app in
            try await TeamFixtures.assign(["/Lab/admin"], to: "administrator")
            try await TeamFixtures.assign(["/Lab/researcher"], to: "jane")
            let team = try await GroupFixtures.createGroup(on: app.db, name: "Lab").requireId()
            let membership = try await TeamFixtures.membership(of: "jane", in: team, on: app.db)
            let jane = AuditActor(issuer: TestApp.researcherIssuer, subject: "jane")
            let person = ResearcherIdentityRepository.Person(displayName: nil, identity: "jane@example.com", email: nil)
            try await ResearcherIdentityRepository.record(jane, as: person, kind: .email, on: app.db)
            let invitation = try await TeamFixtures.invite("inviter", identity: "jane@example.com", to: team, on: app.db)
            let groups = app.grove[GroupService.self]
            let statuses = await Self.concurrently([
                (Self.jane, { @Sendable in _ = try await groups.acceptInvitations() }),
                (TeamFixtures.context("administrator"), { @Sendable in _ = try await groups.removeMember(groupID: team, membershipID: membership) })
            ])
            #expect(statuses == [201, 201])
            #expect(try await TeamAuthority.isMember(jane, on: app.db) == false)
            let stored = try #require(try await TeamInvitationRepository.find(invitation, in: team, on: app.db))
            #expect(stored.state(at: Date()) != .pending)
        }
    }
}
