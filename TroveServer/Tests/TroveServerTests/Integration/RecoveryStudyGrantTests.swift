// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit
import Testing
import TroveAPIServer
@testable import TroveServer
import Vapor
import VaporTesting


@Suite(.enabled(if: Environment.get("TROVE_TEST_POSTGRES_PORT") != nil, "Requires isolated PostgreSQL"))
struct RecoveryStudyGrantTests {
    struct Fixture: Sendable {
        let scope = RecoveryGateTests.Fixture()
        let store = RecoveryMembershipServiceTests.Store()
        let principal = UUID()
        let successorPrincipal = UUID()
        let thirdPrincipal = UUID()

        func withApp(_ body: @escaping @Sendable (Application, RecoveryGateRepository, Members) async throws -> Void) async throws {
            try await TestApp.withApp(
                token: .none,
                grantorAuthority: TeamFixtures.liveAccounts,
                platformAdministration: TeamFixtures.platform,
                repeatableReadDefault: true,
                membershipRecovery: { app in
                    try .active(RecoveryMembershipRuntime(
                        gates: scope.repository(for: app),
                        store: store,
                        epochStarts: [.init(epoch: 1, firstSequence: 1)],
                        principal: { actor, _ in
                            switch actor.subject {
                            case "member": principal
                            case "successor": successorPrincipal
                            case "third": thirdPrincipal
                            default: throw RecoveryGateError.missingTarget
                            }
                        }
                    ))
                }
            ) { app, _ in
                let gates = try await scope.install(on: app)
                let admin = try await TeamFixtures.token("administrator", groups: ["/Test Group/admin"])
                try await TeamFixtures.assign(["/Test Group/researcher"], to: "member")
                try await TeamFixtures.assign(["/Test Group/researcher"], to: "successor")
                try await TeamFixtures.assign(["/Test Group/researcher"], to: "third")
                let members = try await Members(
                    admin: admin,
                    old: TeamFixtures.membership(of: "member", in: scope.team, on: app.db),
                    new: TeamFixtures.membership(of: "successor", in: scope.team, on: app.db),
                    third: TeamFixtures.membership(of: "third", in: scope.team, on: app.db)
                )
                try await body(app, gates, members)
            }
        }
    }

    struct Members: Sendable {
        let admin: String
        let old: UUID
        let new: UUID
        let third: UUID
    }

    static func grant(
        _ kind: Components.Schemas.StudyGrant, member: UUID, study: UUID, admin: String, app: Application
    ) async throws -> StudyAccessGrantRecord {
        let response = try await StudyAccessGrantTests.grant(kind, to: member, study: study, token: admin, app: app)
        try #require(response.status == .created)
        let id = try #require(UUID(uuidString: response.content.decode(Components.Schemas.StudyAccessGrant.self).id))
        return try #require(try await StudyAccessRepository.find(id, study: study, on: app.db))
    }

    private static func assertScopedPending(_ fixture: Fixture, admin: String, gates: RecoveryGateRepository, app: Application) async throws {
        let first = fixture.scope.first
        let sibling = fixture.scope.second
        #expect(try await StudyAccessGrantTests.list(study: first, token: admin, app: app).status == .serviceUnavailable)
        #expect(try await StudyAccessGrantTests.list(study: sibling, token: admin, app: app).status == .ok)
        let blocked = try await app.sendRequest(.GET, "\(apiBasePath)/studies/\(first)") { $0.bearerAuth(admin) }
        #expect(blocked.status != .ok)
        let allowed = try await app.sendRequest(.GET, "\(apiBasePath)/studies/\(sibling)") { $0.bearerAuth(admin) }
        #expect(allowed.status == .ok)
        let roster = try await app.sendRequest(.GET, "\(apiBasePath)/groups/\(fixture.scope.team)/studies") { $0.bearerAuth(admin) }
        #expect(roster.status == .ok)
        let listed = try roster.content.decode([Components.Schemas.StudyListItem].self)
        #expect(listed.map(\.id) == [sibling.uuidString])
        await #expect(throws: RecoveryGateError.pending) {
            try await app.db.transaction { transaction in
                try await TeamRows.useReadCommitted(on: transaction)
                return try await StudyRepository(database: transaction).studyForDisclosure(id: first, on: transaction)
            }
        }
        let visible = try await app.db.transaction { transaction in
            try await TeamRows.useReadCommitted(on: transaction)
            return try await StudyRepository(database: transaction).studyForDisclosure(id: sibling, on: transaction)
        }
        #expect(visible.id == sibling)
        let pending = try #require(try await gates.pendingStudy(first))
        #expect(pending.operation.scopes.read == [.team(fixture.scope.team)])
        #expect(pending.operation.scopes.write == [fixture.scope.child])
    }

    @Test(arguments: [false, true])
    func exactRevocationRetryFencesOnlyAffectedStudy(committed: Bool) async throws {
        let fixture = Fixture()
        try await fixture.withApp { app, gates, members in
            let study = fixture.scope.first
            let old = try await Self.grant(.dataReader, member: members.old, study: study, admin: members.admin, app: app)
            let second = try await Self.grant(.dataReader, member: members.new, study: study, admin: members.admin, app: app)
            await fixture.store.refuse(committed ? "results" : "reservations")
            let id = old.id.uuidString
            #expect(try await StudyAccessGrantTests.revoke(id, study: study, token: members.admin, app: app).status == .serviceUnavailable)
            let pending = try #require(try await gates.pendingStudy(study))
            #expect((pending.outbox != nil) == committed)
            #expect((try await StudyAccessRepository.find(old.id, study: study, on: app.db)?.revokedAt != nil) == committed)
            try await Self.assertScopedPending(fixture, admin: members.admin, gates: gates, app: app)
            _ = try await Self.grant(.dataReader, member: members.new, study: fixture.scope.second, admin: members.admin, app: app)
            let unrelated = try await StudyAccessGrantTests.revoke(second.id.uuidString, study: study, token: members.admin, app: app)
            #expect(unrelated.status == .serviceUnavailable)
            await fixture.store.refuse(nil)
            #expect(try await StudyAccessGrantTests.revoke(id, study: study, token: members.admin, app: app).status == .ok)
            let settled = try await gates.record(pending.operation.id)
            guard case .studyGrantRevoked(let effect) = settled.outbox?.outcome else { throw RecoveryGateError.mismatch }
            #expect(settled.sealed && effect.replacement == nil)
            let time = try await RecoveryStudyGrantRestriction.time(old.id, revoked: true, on: app.db)
            #expect(time == effect.effectiveAtMicroseconds)
            let late = try await Self.grant(.dataReader, member: members.old, study: study, admin: members.admin, app: app)
            #expect(try await StudyAccessGrantTests.revoke(id, study: study, token: members.admin, app: app).status == .ok)
            #expect(try await StudyAccessRepository.find(late.id, study: study, on: app.db)?.revokedAt == nil)
            #expect(try await StudyAccessRepository.find(second.id, study: study, on: app.db)?.revokedAt == nil)
        }
    }

    @Test
    func delegationRevocationUsesStudyRecoveryJournal() async throws {
        let fixture = Fixture()
        try await fixture.withApp { app, gates, members in
            let now = Date()
            let grant = DelegationGrant(
                id: UUID(),
                studyID: fixture.scope.first,
                groupID: fixture.scope.team,
                grantorMembershipID: members.old,
                grantor: .init(issuer: TestApp.researcherIssuer, subject: "member"),
                clientID: "fixture-client",
                preset: .inspectStudy,
                createdAt: now,
                expiresAt: now.addingTimeInterval(600)
            )
            try await app.db.transaction { transaction in
                try await TeamRows.useReadCommitted(on: transaction)
                try await DelegationRepository.create(grant, on: transaction)
            }
            let path = "\(apiBasePath)/studies/\(grant.studyID)/delegations/\(grant.id)/revoke"
            let response = try await app.sendRequest(.POST, path) { $0.bearerAuth(members.admin) }
            #expect(response.status == .ok)
            let unchanged = try await app.db.transaction { transaction in
                try await DelegationRepository.find(id: grant.id, studyID: grant.studyID, on: transaction)
            }
            #expect(unchanged?.revokedAt != nil)
            #expect(try await gates.pendingStudy(grant.studyID) == nil)
        }
    }

    @Test
    func principalReplacementAuditRollbackAndSealedRetry() async throws {
        let fixture = Fixture()
        try await fixture.withApp { app, gates, members in
            let study = fixture.scope.first
            let old = try await Self.grant(.principalInvestigator, member: members.old, study: study, admin: members.admin, app: app)
            let tag = try await StudyAccessGrantTests.piTag(study: study, token: members.admin, app: app)
            try await TaskCompletionFixture.failAudit(.studyAccessGranted, on: app)
            let failed = try await StudyAccessGrantTests.namePI(members.new, study: study, token: members.admin, tag: tag, app: app)
            #expect(failed.status == .internalServerError)
            let pending = try #require(try await gates.pendingStudy(study))
            #expect(pending.reservation != nil && pending.outbox == nil)
            #expect(try await StudyAccessRepository.active(study: study, on: app.db).map(\.id) == [old.id])
            let sql = try #require(app.db as? any SQLDatabase)
            try await sql.raw("DROP TRIGGER reject_task_audit ON audit_events").run()
            await fixture.store.refuse("results")
            let unsealed = try await StudyAccessGrantTests.namePI(members.new, study: study, token: members.admin, tag: tag, app: app)
            #expect(unsealed.status == .serviceUnavailable)
            let committed = try await gates.record(pending.operation.id)
            guard case .studyGrantRevoked(let effect) = committed.outbox?.outcome else { throw RecoveryGateError.mismatch }
            let replacement = try #require(effect.replacement)
            #expect(try await StudyAccessRepository.active(study: study, on: app.db).map(\.id) == [replacement.grantID])
            try await Self.assertScopedPending(fixture, admin: members.admin, gates: gates, app: app)
            await fixture.store.refuse(nil)
            let response = try await StudyAccessGrantTests.namePI(members.new, study: study, token: members.admin, tag: tag, app: app)
            #expect(response.status == .created)
            #expect(try response.content.decode(Components.Schemas.StudyAccessGrant.self).id == replacement.grantID.uuidString)
            #expect(try await gates.record(pending.operation.id).sealed)
            #expect(try await sql.raw("""
                SELECT id FROM audit_events WHERE target_id = \(bind: old.id) AND action = 'study.access.revoked'
                """)
                .all().count == 1)
        }
    }

    @Test
    func pendingPIReplacementCannotBeSealedWithChangedStateTag() async throws {
        let fixture = Fixture()
        try await fixture.withApp { app, gates, members in
            let study = fixture.scope.first
            let old = try await Self.grant(.principalInvestigator, member: members.old, study: study, admin: members.admin, app: app)
            let reviewed = try await StudyAccessGrantTests.piTag(study: study, token: members.admin, app: app)
            await fixture.store.refuse("results")
            let first = try await StudyAccessGrantTests.namePI(members.new, study: study, token: members.admin, tag: reviewed, app: app)
            #expect(first.status == .serviceUnavailable)
            let pending = try #require(try await gates.pendingStudy(study))
            let changed = PrincipalInvestigatorTag(studyID: study, grantID: old.id, digest: String(repeating: "0", count: 64)).value
            await fixture.store.refuse(nil)
            let wrong = try await StudyAccessGrantTests.namePI(members.new, study: study, token: members.admin, tag: changed, app: app)
            #expect(wrong.status == .serviceUnavailable)
            #expect(try await !gates.record(pending.operation.id).sealed)
            let exact = try await StudyAccessGrantTests.namePI(members.new, study: study, token: members.admin, tag: reviewed, app: app)
            #expect(exact.status == .created)
            #expect(try await gates.record(pending.operation.id).sealed)
        }
    }

    @Test
    func recoveredVacancyRequiresThePostRevocationTag() async throws {
        let fixture = Fixture()
        try await fixture.withApp { app, _, members in
            let study = fixture.scope.first
            let vacant = try await StudyAccessGrantTests.piTag(study: study, token: members.admin, app: app)
            let old = try await Self.grant(.principalInvestigator, member: members.old, study: study, admin: members.admin, app: app)
            #expect(try await StudyAccessGrantTests.revoke(old.id.uuidString, study: study, token: members.admin, app: app).status == .ok)
            let newVacancy = try await StudyAccessGrantTests.piTag(study: study, token: members.admin, app: app)
            #expect(newVacancy != vacant)
            let stale = try await StudyAccessGrantTests.namePI(members.old, study: study, token: members.admin, tag: vacant, app: app)
            #expect(stale.status == .preconditionFailed)
            #expect(try await StudyAccessRepository.active(study: study, on: app.db).isEmpty)
            let fresh = try await StudyAccessGrantTests.namePI(members.new, study: study, token: members.admin, tag: newVacancy, app: app)
            #expect(fresh.status == .created)
            #expect(try await StudyAccessRepository.find(old.id, study: study, on: app.db)?.revokedAt != nil)
        }
    }

    @Test
    func lostPIResponseAndInterveningReplacementCannotRevokeLaterGrant() async throws {
        let fixture = Fixture()
        try await fixture.withApp { app, gates, members in
            let study = fixture.scope.first
            _ = try await Self.grant(.principalInvestigator, member: members.old, study: study, admin: members.admin, app: app)
            let firstTag = try await StudyAccessGrantTests.piTag(study: study, token: members.admin, app: app)
            let absent = try await StudyAccessGrantTests.namePI(members.new, study: study, token: members.admin, tag: nil, app: app)
            #expect(absent.status == .preconditionFailed)
            #expect(try await gates.pendingStudy(study) == nil)
            // A first client loses the response. The next administrator reads a new tag before changing the PI.
            let first = try await StudyAccessGrantTests.namePI(members.new, study: study, token: members.admin, tag: firstTag, app: app)
            #expect(first.status == .created)
            let nextTag = try await StudyAccessGrantTests.piTag(study: study, token: members.admin, app: app)
            let next = try await StudyAccessGrantTests.namePI(members.third, study: study, token: members.admin, tag: nextTag, app: app)
            #expect(next.status == .created)
            let later = try next.content.decode(Components.Schemas.StudyAccessGrant.self)
            let delayed = try await StudyAccessGrantTests.namePI(members.new, study: study, token: members.admin, tag: firstTag, app: app)
            #expect(delayed.status == .preconditionFailed)
            #expect(try await StudyAccessRepository.active(study: study, on: app.db).map(\.id.uuidString) == [later.id])
            #expect(try await gates.pendingStudy(study) == nil)
            let fresh = try await StudyAccessGrantTests.piTag(study: study, token: members.admin, app: app)
            let legitimate = try await StudyAccessGrantTests.namePI(members.new, study: study, token: members.admin, tag: fresh, app: app)
            #expect(legitimate.status == .created)
        }
    }
}


extension RecoveryStudyGrantTests {
    private static func configureReplacementWriter(
        _ writer: RecoveryJournalBinding, fixture: Fixture, on app: Application
    ) async throws {
        let attempts = try RecoveryGateAttemptPool.open(for: app, servingDatabase: app.db)
        let replacement = RecoveryGateRepository(writer: writer, database: app.db, attemptPool: attempts)
        let runtime = try RecoveryMembershipRuntime(
            gates: replacement,
            store: fixture.store,
            epochStarts: [.init(epoch: 1, firstSequence: 1), .init(epoch: 2, firstSequence: 1)],
            principal: { _, _ in throw RecoveryGateError.missingTarget }
        )
        try await configureServices(
            for: app,
            storageProvider: InMemoryObjectStorageProvider(),
            validator: FHIRValidationClient(application: app),
            sourceKeyring: TestApp.sourceKeyring(),
            grantorAuthority: TeamFixtures.liveAccounts,
            platformAdministration: TeamFixtures.platform,
            teamInvitations: TeamInvitationSettings(),
            studyCanonicalBase: TestApp.studyCanonicalBase,
            membershipRecovery: .active(runtime)
        )
        _ = try await TestApp.configureTransport(for: app)
        try await replacement.transition(.activate)
    }

    @Test
    func restoredVacancyRejectsPreRecoveryPITag() async throws {
        let fixture = Fixture()
        try await fixture.withApp { app, gates, members in
            let study = fixture.scope.first
            let before = try await StudyAccessGrantTests.piTag(study: study, token: members.admin, app: app)
            #expect(try PrincipalInvestigatorTag.parse(before, studyID: study).grantID == nil)
            try await gates.transition(.fence)
            try await gates.transition(.replace(epoch: 2))
            let writer = RecoveryJournalBinding(
                environmentID: gates.writer.environmentID, datasetGeneration: gates.writer.datasetGeneration, writerEpoch: 2
            )
            // Reopen the identical vacant checkpoint under a newly qualified writer.
            try await TestDatabase.withRestartedApplication(app) { reopened in
                try await Self.configureReplacementWriter(writer, fixture: fixture, on: reopened)
                let fresh = try await StudyAccessGrantTests.piTag(study: study, token: members.admin, app: reopened)
                #expect(fresh != before)
                #expect(try PrincipalInvestigatorTag.parse(fresh, studyID: study).grantID == nil)
                let stale = try await StudyAccessGrantTests.namePI(members.old, study: study, token: members.admin, tag: before, app: reopened)
                #expect(stale.status == .preconditionFailed)
                #expect(try await StudyAccessRepository.active(study: study, on: reopened.db).isEmpty)
                _ = try await Self.grant(.dataReader, member: members.old, study: study, admin: members.admin, app: reopened)
                #expect(try await StudyAccessGrantTests.piTag(study: study, token: members.admin, app: reopened) == fresh)
                let accepted = try await StudyAccessGrantTests.namePI(members.new, study: study, token: members.admin, tag: fresh, app: reopened)
                #expect(accepted.status == .created)
            }
        }
    }
}
