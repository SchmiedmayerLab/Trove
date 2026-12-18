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
import Synchronization
import Testing
import TroveAPIServer
@testable import TroveServer
import Vapor


/// Invitations, their acceptance and study creation on PostgreSQL with repeatable read as the database default.
@Suite(.enabled(if: Environment.get("TROVE_TEST_POSTGRES_PORT") != nil, "Requires PostgreSQL lock waits"))
struct TeamInvitationConcurrencyTests {
    private typealias Shared = TeamAdministrationConcurrencyTests

    @Test
    func anAcceptanceRacingARevocationEndsInOneOfThem() async throws {
        try await TeamFixtures.withApp(teamInvitations: TeamInvitationTests.emailDomains, repeatableReadDefault: true) { app in
            let team = try await GroupFixtures.createGroup(on: app.db, name: "Lab").requireId()
            let invitation = try await TeamFixtures.invite("inviter", identity: "jane@example.com", to: team, on: app.db)
            let groups = app.grove[GroupService.self]
            let statuses = await Shared.concurrently([
                (Shared.jane, { @Sendable in _ = try await groups.acceptInvitations() }),
                (Shared.platform, { @Sendable in _ = try await groups.revokeInvitation(groupID: team, invitationID: invitation) })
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
            let statuses = await Shared.concurrently([
                (Shared.jane, { @Sendable in _ = try await groups.acceptInvitations() }),
                (TeamFixtures.context("administrator"), { @Sendable in _ = try await groups.removeMember(groupID: team, membershipID: membership) })
            ])
            #expect(statuses == [201, 201])
            #expect(try await TeamAuthority.isMember(jane, on: app.db) == false)
            let stored = try #require(try await TeamInvitationRepository.find(invitation, in: team, on: app.db))
            #expect(stored.state(at: Date()) != .pending)
        }
    }

    @Test
    func aStudyCreationWaitingForTheTeamLockSeesADemotion() async throws {
        try await TeamFixtures.withApp(repeatableReadDefault: true) { app in
            try await TeamFixtures.assign(["/Lab/admin"], to: "administrator")
            let team = try await GroupFixtures.createGroup(on: app.db, name: "Lab").requireId()
            let studies = app.grove[StudyService.self]
            let (waiting, blocked) = try await app.db.transaction { held -> (Task<Int, Never>, Bool) in
                guard let sql = held as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
                try await sql.raw("SET TRANSACTION ISOLATION LEVEL READ COMMITTED").run()
                guard try await TeamRows.lock(team, on: held) != nil else { throw ServerError.unexpectedError }
                try await TeamFixtures.changeRole(in: team, to: .researcher, on: held, of: "administrator")
                let waiting = Task {
                    await Shared.status {
                        try await AuthContext.$current.withValue(TeamFixtures.context("administrator")) {
                            let study = Study(
                                groupId: team,
                                locales: [.enUS],
                                icon: "heart",
                                details: StudyDetailData(sourceLanguage: try #require(LanguageTag(rawValue: "en")), source: .init(title: "Lab")),
                                enrollmentCondition: .none,
                                readinessFacts: StudyFixtures.completeReadinessFacts()
                            )
                            return try await studies.createStudy(groupId: team, study: study)
                        }
                    }
                }
                return (waiting, try await Shared.blocksAnotherTransaction(on: sql))
            }
            #expect(blocked, "The creation waits for the team lock")
            #expect(await waiting.value == 403)
            #expect(try await Study.query(on: app.db).count() == 0)
        }
    }

    @Test
    func concurrentInvitationsAndAcceptancesOfOneIdentityCountOnce() async throws {
        try await TeamFixtures.withApp(teamInvitations: TeamInvitationTests.emailDomains, repeatableReadDefault: true) { app in
            try await TeamFixtures.assign(["/Lab/admin"], to: "administrator")
            let team = try await GroupFixtures.createGroup(on: app.db, name: "Lab").requireId()
            let groups = app.grove[GroupService.self]
            let invite: @Sendable () async throws -> Void = {
                _ = try await groups.createInvitation(groupID: team, identity: "jane@example.com", role: .researcher, expiresAt: nil)
            }
            #expect(await Shared.concurrently(as: TeamFixtures.context("administrator"), [invite, invite]) == [201, 409])
            let accepted = Mutex(0)
            let accept: @Sendable () async throws -> Void = {
                let count = try await groups.acceptInvitations().accepted.count
                accepted.withLock { $0 += count }
            }
            #expect(await Shared.concurrently(as: Shared.jane, [accept, accept]) == [201, 201])
            #expect(accepted.withLock { $0 } == 1)
            #expect(try await TeamAuthority.role(of: .init(issuer: TestApp.researcherIssuer, subject: "jane"), in: team, on: app.db) == .researcher)
        }
    }

    @Test
    func aDraftDeletionWaitingForTheTeamLockSeesADemotion() async throws {
        try await TeamFixtures.withApp(repeatableReadDefault: true) { app in
            try await TeamFixtures.assign(["/Lab/admin"], to: "administrator")
            let team = try await GroupFixtures.createGroup(on: app.db, name: "Lab").requireId()
            let study = try await StudyFixtures.createStudy(on: app.db, groupId: team)
            let (id, revision) = (try study.requireId(), study.draftRevision)
            let studies = app.grove[StudyService.self]
            let (waiting, blocked) = try await app.db.transaction { held -> (Task<Int, Never>, Bool) in
                guard let sql = held as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
                try await sql.raw("SET TRANSACTION ISOLATION LEVEL READ COMMITTED").run()
                guard try await TeamRows.lock(team, on: held) != nil else { throw ServerError.unexpectedError }
                try await TeamFixtures.changeRole(in: team, to: .researcher, on: held, of: "administrator")
                let waiting = Task {
                    await Shared.status {
                        try await AuthContext.$current.withValue(TeamFixtures.context("administrator")) {
                            try await studies.deleteStudy(id: id, expectedRevision: revision)
                        }
                    }
                }
                return (waiting, try await Shared.blocksAnotherTransaction(on: sql))
            }
            #expect(blocked, "The deletion waits for the team lock")
            #expect(await waiting.value == 403)
            #expect(try await Study.find(id, on: app.db) != nil)
        }
    }
}
