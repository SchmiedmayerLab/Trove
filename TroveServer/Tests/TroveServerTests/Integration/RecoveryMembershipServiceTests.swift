// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit
import Testing
@testable import TroveServer
import Vapor
import VaporTesting


@Suite(.enabled(if: Environment.get("TROVE_TEST_POSTGRES_PORT") != nil, "Requires isolated PostgreSQL"))
struct RecoveryMembershipServiceTests {
    actor Store: RecoveryJournalStore {
        let inner = JournalTestStore()
        private var refusedPrefix: String?
        private var loseResultReadback = false
        private var beforeRead: (@Sendable () async throws -> Void)?

        func beforeNextResultRead(_ action: @escaping @Sendable () async throws -> Void) {
            beforeRead = action
        }

        func loseNextResultReadback() {
            loseResultReadback = true
        }

        func refuse(_ kind: String?) {
            refusedPrefix = kind
        }

        func createIfAbsent(key: String, bytes: Data) async throws {
            if let refusedPrefix, key.contains("/\(refusedPrefix)/") {
                throw RecoveryJournalError.storageUnavailable
            }
            if loseResultReadback, key.contains("/results/") {
                loseResultReadback = false
                await inner.failNextCreate(.afterWriteAndReadback)
            }
            try await inner.createIfAbsent(key: key, bytes: bytes)
        }

        func read(key: String) async throws -> Data? {
            if key.contains("/results/"), let action = beforeRead {
                beforeRead = nil
                try await action()
            }
            return try await inner.read(key: key)
        }

        func keys(prefix: String) async -> [String] { await inner.keys(prefix: prefix) }
    }

    private struct Setup: Sendable {
        let fixture = RecoveryGateTests.Fixture()
        let store = Store()
        let principal = UUID()
        let otherPrincipal = UUID()

        func withApp(_ body: @escaping @Sendable (Application, RecoveryGateRepository, RecoveryJournal) async throws -> Void) async throws {
            try await TestApp.withApp(
                token: .none,
                grantorAuthority: TeamFixtures.liveAccounts,
                platformAdministration: TeamFixtures.platform,
                repeatableReadDefault: true,
                membershipRecovery: { app in
                    try .active(RecoveryMembershipRuntime(
                        gates: fixture.repository(for: app),
                        store: store,
                        epochStarts: [.init(epoch: 1, firstSequence: 1)],
                        principal: { actor, _ in
                            switch actor.subject {
                            case "member": principal
                            case "other-member": otherPrincipal
                            default: throw RecoveryGateError.missingTarget
                            }
                        }
                    ))
                }
            ) { app, _ in
                let gates = try await fixture.install(on: app)
                let journal = try RecoveryJournal(
                    store: store, reservationAuthority: gates, binding: fixture.writer, epochStarts: [.init(epoch: 1, firstSequence: 1)]
                )
                try await body(app, gates, journal)
            }
        }
    }

    private static func createdInvitation(in team: UUID, on database: any Database) async throws -> UUID {
        try await database.transaction { transaction in
            try await TeamRows.useReadCommitted(on: transaction)
            _ = try await TeamRows.lock(team, on: transaction)
            let now = Date()
            let invitation = try await TeamInvitationRepository.insert(
                .init(
                    identity: "colleague@example.test",
                    kind: .email,
                    role: .researcher,
                    group: team,
                    createdAt: now,
                    expiresAt: now.addingTimeInterval(86_400)
                ),
                by: .init(issuer: TestApp.researcherIssuer, subject: "member"),
                on: transaction
            )
            return invitation.id
        }
    }

    private static func verifyAudit(_ effect: RecoveryMembershipEffect, on database: any Database) async throws {
        let sql = try #require(database as? any SQLDatabase)
        for id in [effect.auditID] + effect.invitations.map(\.auditID) + effect.grants.map(\.auditID) {
            #expect(try await sql.raw("SELECT id FROM audit_events WHERE id = \(bind: id)").all().count == 1)
        }
    }

    @Test
    func removalWaitsForResultAndUnrelatedTeamCanContinue() async throws { // swiftlint:disable:this function_body_length
        let setup = Setup()
        try await setup.withApp { app, gates, journal in // swiftlint:disable:this closure_body_length
            let team = setup.fixture.team
            let other = setup.fixture.other
            let admin = try await TeamFixtures.token("administrator", groups: ["/Test Group/admin", "/Other/admin"])
            try await TeamFixtures.assign(["/Test Group/admin", "/Test Group/data-reader", "/Test Group/study-editor"], to: "member")
            try await TeamFixtures.assign(["/Other/researcher"], to: "other-member")
            let member = try await TeamFixtures.membership(of: "member", in: team, on: app.db)
            let otherMember = try await TeamFixtures.membership(of: "other-member", in: other, on: app.db)
            let invited = try await TeamFixtures.invite("member", identity: "member@example.test", to: team, on: app.db)
            let created = try await Self.createdInvitation(in: team, on: app.db)
            let grants = try await StudyAccessRepository.active(membership: member, on: app.db)
            #expect(!grants.isEmpty)

            await setup.store.refuse("results")
            #expect(try await TeamMemberTests.remove(member, from: team, token: admin, app: app).status == .serviceUnavailable)
            let pending = try #require(try await gates.pendingMembership(in: team))
            let result = try #require(pending.outbox)
            guard case .restricted(let effect) = result.outcome else {
                Issue.record("Expected committed restriction")
                return
            }
            #expect(!pending.sealed)
            #expect(try pending.operation.request.membership.membershipID == member)
            #expect(try pending.operation.request.membership.principalID == setup.principal)
            #expect(try pending.operation.request.membership.predecessorVersion == 1)
            #expect(effect.resultingVersion == 2)
            #expect(Set(effect.invitations.map(\.invitationID)) == [invited, created])
            #expect(Set(effect.grants.map(\.grantID)) == Set(grants.map(\.id)))
            #expect(pending.operation.scopes.write == Set(grants.map { RecoveryScopeID.study(team: team, study: $0.studyID) }).union([.team(team)]))
            #expect(try await TeamMembershipRepository.find(member, in: team, on: app.db)?.removedAt != nil)
            #expect(try await StudyAccessRepository.active(membership: member, on: app.db).isEmpty)
            for revocation in effect.invitations {
                let invitation = try #require(try await TeamInvitationRepository.find(revocation.invitationID, in: team, on: app.db))
                let time = try #require(invitation.revokedAt)
                #expect(try GroupService.microseconds(time) == revocation.effectiveAtMicroseconds)
            }
            for revocation in effect.grants {
                let grant = try #require(try await StudyAccessRepository.find(revocation.grantID, study: revocation.studyID, on: app.db))
                let time = try #require(grant.revokedAt)
                #expect(try GroupService.microseconds(time) == revocation.effectiveAtMicroseconds)
            }
            try await Self.verifyAudit(effect, on: app.db)
            #expect(try await journal.history(minimumTip: 1).pending == [1])
            #expect(try await TeamMemberTests.members(team, token: admin, app: app).status == .serviceUnavailable)
            #expect(try await StudyAccessGrantTests.list(study: setup.fixture.first, token: admin, app: app).status == .serviceUnavailable)
            #expect(try await app.sendRequest(.GET, "\(apiBasePath)/groups/\(team)/invitations") { request in
                request.bearerAuth(admin)
            }.status == .serviceUnavailable)
            #expect(try await TeamMemberTests.members(other, token: admin, app: app).status == .ok)
            #expect(try await TeamMemberTests.remove(member, from: team, token: admin, app: app).status == .serviceUnavailable)
            let stranger = try await TeamFixtures.token("stranger")
            #expect(try await TeamMemberTests.remove(member, from: team, token: stranger, app: app).status == .forbidden)

            await setup.store.refuse(nil)
            #expect(try await TeamMemberTests.remove(otherMember, from: other, token: admin, app: app).status == .ok)
            #expect(try await journal.history(minimumTip: 2).pending == [1])
            #expect(try await TeamMemberTests.remove(member, from: team, token: admin, app: app).status == .ok)
            #expect(try await gates.record(pending.operation.id).sealed)
            #expect(try await journal.history(minimumTip: 2).sealedPrefix == 2)
            let audit = try await TeamFixtures.auditRows(on: app.db)
            #expect(try await TeamMemberTests.remove(member, from: team, token: admin, app: app).status == .ok)
            #expect(try await TeamFixtures.auditRows(on: app.db) == audit)
            #expect(try await journal.history(minimumTip: 2).tip == 2)
        }
    }

    @Test
    func demotionReservesBeforeMutationAndRegrantAdvancesIncarnationVersion() async throws {
        let setup = Setup()
        try await setup.withApp { app, gates, journal in // swiftlint:disable:this closure_body_length
            let team = setup.fixture.team
            let admin = try await TeamFixtures.token("administrator", groups: ["/Test Group/admin"])
            try await TeamFixtures.assign(["/Test Group/admin", "/Test Group/data-reader"], to: "member")
            let member = try await TeamFixtures.membership(of: "member", in: team, on: app.db)
            let invited = try await TeamFixtures.invite("member", identity: "member@example.test", to: team, on: app.db)
            let created = try await Self.createdInvitation(in: team, on: app.db)
            let grants = try await StudyAccessRepository.active(membership: member, on: app.db)
            #expect(!grants.isEmpty)

            await setup.store.refuse("reservations")
            #expect(try await TeamMemberTests.setRole(.researcher, of: member, in: team, token: admin, app: app).status == .serviceUnavailable)
            let pending = try #require(try await gates.pendingMembership(in: team))
            #expect(pending.outbox == nil)
            #expect(try await TeamMembershipRepository.find(member, in: team, on: app.db)?.role == .admin)
            #expect(try await TeamInvitationRepository.find(created, in: team, on: app.db)?.revokedAt == nil)
            #expect(try await TeamMemberTests.setRole(.admin, of: member, in: team, token: admin, app: app).status == .serviceUnavailable)
            #expect(try await TeamMemberTests.remove(member, from: team, token: admin, app: app).status == .serviceUnavailable)

            await setup.store.refuse(nil)
            #expect(try await TeamMemberTests.setRole(.researcher, of: member, in: team, token: admin, app: app).status == .ok)
            let sealed = try await gates.record(pending.operation.id)
            let outcome = try #require(sealed.outbox)
            guard case .restricted(let effect) = outcome.outcome else {
                Issue.record("Expected committed demotion")
                return
            }
            #expect(sealed.sealed && effect.state == .researcher && effect.resultingVersion == 2)
            #expect(effect.invitations.map(\.invitationID) == [created] && effect.grants.isEmpty)
            #expect(try await TeamInvitationRepository.find(invited, in: team, on: app.db)?.revokedAt == nil)
            #expect(try await StudyAccessRepository.active(membership: member, on: app.db).map(\.id) == grants.map(\.id))
            try await Self.verifyAudit(effect, on: app.db)
            let audit = try await TeamFixtures.auditRows(on: app.db)
            let stale = try await TeamMemberTests.setRole(.researcher, of: member, in: team, token: admin, app: app)
            #expect(stale.status == .preconditionFailed)
            #expect(try await TeamFixtures.auditRows(on: app.db) == audit)
            #expect(try await journal.history(minimumTip: 1).tip == 1)

            let last = try await TeamFixtures.membership(of: "administrator", in: team, on: app.db)
            #expect(try await TeamMemberTests.remove(last, from: team, token: admin, app: app).status == .conflict)
            #expect(try await TeamMemberTests.setRole(.researcher, of: last, in: team, token: admin, app: app).status == .conflict)
            let promoted = try await TeamMemberTests.setRole(.admin, of: member, in: team, token: admin, app: app, version: 2)
            #expect(promoted.status == .ok)
            let fresh = try await TeamMemberTests.setRole(.researcher, of: member, in: team, token: admin, app: app, version: 3)
            #expect(fresh.status == .ok)
            let history = try await journal.history(minimumTip: 2)
            #expect(history.sealedPrefix == 2)
            #expect(try history.entries[1].reservation.operation.membership.predecessorVersion == 3)
            #expect(try history.entries[1].reservation.operation.membership.membershipID == member)
            #expect(history.entries[1].reservation.operationID != pending.operation.id)
            #expect(try await TeamMembershipRepository.find(member, in: team, on: app.db)?.version == 4)
        }
    }

    @Test
    func changedClosureSealsRejectionBeforeFreshRestriction() async throws {
        let setup = Setup()
        try await setup.withApp { app, gates, journal in
            let team = setup.fixture.team
            let admin = try await TeamFixtures.token("administrator", groups: ["/Test Group/admin"])
            try await TeamFixtures.assign(["/Test Group/admin"], to: "member")
            let member = try await TeamFixtures.membership(of: "member", in: team, on: app.db)
            await setup.store.refuse("reservations")
            #expect(try await TeamMemberTests.setRole(.researcher, of: member, in: team, token: admin, app: app).status == .serviceUnavailable)
            let pending = try #require(try await gates.pendingMembership(in: team))
            #expect(try pending.operation.request.membership.invitationIDs.isEmpty)

            // Simulate dependency drift outside the covered group entry points while the reservation is unresolved.
            let invitation = try await Self.createdInvitation(in: team, on: app.db)
            await setup.store.refuse(nil)
            #expect(try await TeamMemberTests.setRole(.researcher, of: member, in: team, token: admin, app: app).status == .conflict)
            let rejected = try await gates.record(pending.operation.id)
            #expect(rejected.sealed && rejected.outbox?.outcome == .rejected)
            #expect(try await TeamMembershipRepository.find(member, in: team, on: app.db)?.role == .admin)
            #expect(try await TeamInvitationRepository.find(invitation, in: team, on: app.db)?.revokedAt == nil)
            #expect(try await TeamFixtures.auditRows(on: app.db).isEmpty)

            #expect(try await TeamMemberTests.setRole(.researcher, of: member, in: team, token: admin, app: app).status == .ok)
            let history = try await journal.history(minimumTip: 2)
            #expect(history.sealedPrefix == 2)
            #expect(try history.entries[1].reservation.operation.membership.invitationIDs == [invitation])
            #expect(try await TeamMembershipRepository.find(member, in: team, on: app.db)?.role == .researcher)
            #expect(try await TeamInvitationRepository.find(invitation, in: team, on: app.db)?.revokedAt != nil)
        }
    }
}


extension RecoveryMembershipServiceTests {
    @Test
    func ambiguousStoredResultKeepsFenceAndMissingPrincipalCannotReserve() async throws {
        let setup = Setup()
        try await setup.withApp { app, gates, journal in
            let team = setup.fixture.team
            let admin = try await TeamFixtures.token("administrator", groups: ["/Test Group/admin"])
            try await TeamFixtures.assign(["/Test Group/researcher"], to: "unmapped")
            try await TeamFixtures.assign(["/Test Group/researcher"], to: "member")
            let unmapped = try await TeamFixtures.membership(of: "unmapped", in: team, on: app.db)
            let member = try await TeamFixtures.membership(of: "member", in: team, on: app.db)
            #expect(try await TeamMemberTests.remove(unmapped, from: team, token: admin, app: app).status == .serviceUnavailable)
            #expect(try await gates.pendingMembership(in: team) == nil)
            #expect(try await journal.history(minimumTip: 0).tip == 0)
            #expect(try await TeamMembershipRepository.find(unmapped, in: team, on: app.db)?.removedAt == nil)

            await setup.store.loseNextResultReadback()
            #expect(try await TeamMemberTests.remove(member, from: team, token: admin, app: app).status == .serviceUnavailable)
            let pending = try #require(try await gates.pendingMembership(in: team))
            #expect(pending.outbox != nil && !pending.sealed)
            #expect(try await journal.history(minimumTip: 1).sealedPrefix == 1)
            #expect(try await TeamMemberTests.members(team, token: admin, app: app).status == .serviceUnavailable)
            let audit = try await TeamFixtures.auditRows(on: app.db)

            #expect(try await TeamMemberTests.remove(member, from: team, token: admin, app: app).status == .ok)
            #expect(try await gates.record(pending.operation.id).sealed)
            #expect(try await TeamFixtures.auditRows(on: app.db) == audit)
            #expect(try await TeamMemberTests.members(team, token: admin, app: app).status == .ok)
            #expect(try await journal.history(minimumTip: 1).tip == 1)
        }
    }
}


extension RecoveryMembershipServiceTests {
    @Test
    func lostDemotionResponseCannotUndoLaterPromotion() async throws {
        let setup = Setup()
        try await setup.withApp { app, gates, journal in
            let team = setup.fixture.team
            let admin = try await TeamFixtures.token("administrator", groups: ["/Test Group/admin"])
            try await TeamFixtures.assign(["/Test Group/admin"], to: "member")
            let member = try await TeamFixtures.membership(of: "member", in: team, on: app.db)
            await setup.store.loseNextResultReadback()
            let lost = try await TeamMemberTests.setRole(.researcher, of: member, in: team, token: admin, app: app)
            #expect(lost.status == .serviceUnavailable)
            let wrong = try await TeamMemberTests.setRole(.researcher, of: member, in: team, token: admin, app: app, version: 2)
            #expect(wrong.status == .preconditionFailed)
            #expect(try await gates.pendingMembership(in: team) != nil)
            #expect(try await TeamMemberTests.setRole(.researcher, of: member, in: team, token: admin, app: app).status == .ok)
            let promotion = try await TeamMemberTests.setRole(.admin, of: member, in: team, token: admin, app: app, version: 2)
            #expect(promotion.status == .ok)
            let audit = try await TeamFixtures.auditRows(on: app.db)
            let replay = try await TeamMemberTests.setRole(.researcher, of: member, in: team, token: admin, app: app)
            #expect(replay.status == .preconditionFailed)
            let current = try #require(try await TeamMembershipRepository.find(member, in: team, on: app.db))
            #expect(current.role == .admin && current.version == 3)
            #expect(try await TeamFixtures.auditRows(on: app.db) == audit)
            #expect(try await gates.pendingMembership(in: team) == nil)
            #expect(try await journal.history(minimumTip: 1).tip == 1)
        }
    }

    @Test
    func retryLosingAuthorityDuringResultReadbackCannotReturnMembership() async throws {
        let setup = Setup()
        try await setup.withApp { app, gates, _ in
            let team = setup.fixture.team
            let admin = try await TeamFixtures.token("administrator", groups: ["/Test Group/admin"])
            let other = try await TeamFixtures.token("other", groups: ["/Test Group/admin"])
            try await TeamFixtures.assign(["/Test Group/researcher"], to: "member")
            let member = try await TeamFixtures.membership(of: "member", in: team, on: app.db)
            await setup.store.refuse("results")
            #expect(try await TeamMemberTests.remove(member, from: team, token: admin, app: app).status == .serviceUnavailable)
            await setup.store.refuse(nil)
            await setup.store.beforeNextResultRead {
                try await TeamFixtures.removeMembership(from: team, on: app.db, of: "administrator")
            }
            #expect(try await TeamMemberTests.remove(member, from: team, token: admin, app: app).status == .forbidden)
            #expect(try await gates.pendingMembership(in: team) != nil)
            #expect(try await TeamMemberTests.remove(member, from: team, token: other, app: app).status == .ok)
        }
    }

    @Test
    func principalInvestigatorRosterFencesTheQualifyingStudy() async throws {
        let setup = Setup()
        try await setup.withApp { app, gates, _ in
            let team = setup.fixture.team
            let admin = try await TeamFixtures.token("administrator", groups: ["/Test Group/admin"])
            let investigator = try await TeamFixtures.token("lead", groups: ["/Test Group/researcher", "/Test Group/principal-investigator"])
            #expect(try await TeamMemberTests.members(team, token: investigator, app: app).status == .ok)
            let study = min(setup.fixture.first.uuidString, setup.fixture.second.uuidString)
            let key = study == setup.fixture.first.uuidString ? setup.fixture.child : setup.fixture.sibling
            try await setup.fixture.probe(key).register(on: gates)
            #expect(try await TeamMemberTests.members(team, token: investigator, app: app).status == .ok)
            #expect(try await TeamMemberTests.members(team, token: admin, app: app).status == .ok)
            let sibling = key == setup.fixture.child ? setup.fixture.sibling : setup.fixture.child
            try await setup.fixture.probe(sibling).register(on: gates)
            #expect(try await TeamMemberTests.members(team, token: investigator, app: app).status == .serviceUnavailable)
            #expect(try await TeamMemberTests.members(team, token: admin, app: app).status == .ok)
        }
    }
}


extension RecoveryMembershipServiceTests {
    @Test
    func auditRollbackCannotRecreateAConfirmedReservation() async throws {
        let setup = Setup()
        try await setup.withApp { app, gates, journal in
            let team = setup.fixture.team
            let admin = try await TeamFixtures.token("administrator", groups: ["/Test Group/admin"])
            try await TeamFixtures.assign(["/Test Group/researcher"], to: "member")
            let member = try await TeamFixtures.membership(of: "member", in: team, on: app.db)
            let sql = try #require(app.db as? any SQLDatabase)
            try await TaskCompletionFixture.failAudit(.teamMemberRemoved, on: app)
            let response = try await TeamMemberTests.remove(member, from: team, token: admin, app: app)
            #expect(response.status == .internalServerError)
            try await sql.raw("DROP TRIGGER reject_task_audit ON audit_events").run()
            let record = try #require(try await gates.pendingMembership(in: team))
            let reservation = try #require(record.reservation)
            let digest = try RecoveryJournalEncoding.digest(RecoveryJournalEncoding.encode(reservation))
            #expect(record.winnerDigest == digest)
            #expect(record.outbox == nil && record.attemptID == nil)
            #expect(try await journal.readReservation(at: 1) == reservation)
            let key = setup.fixture.writer.prefix + "reservations/1"
            await setup.store.inner.remove(key: key)
            #expect(try await TeamMemberTests.remove(member, from: team, token: admin, app: app).status == .serviceUnavailable)
            #expect(try await journal.readReservation(at: 1) == nil)
            #expect(await setup.store.inner.createAttempts == 1)
            let pending = try #require(try await gates.pendingMembership(in: team))
            #expect(pending.attemptQuiesced && pending.outbox == nil && pending.winnerDigest == record.winnerDigest)
            let original = try #require(try await TeamMembershipRepository.find(member, in: team, on: app.db))
            #expect(original.removedAt == nil && original.version == 1)
            #expect(try await sql.raw("SELECT id FROM audit_events WHERE target_id = \(bind: member)").all().isEmpty)
            try await setup.store.inner.inject(key: key, record: reservation)
            #expect(try await TeamMemberTests.remove(member, from: team, token: admin, app: app).status == .ok)
            #expect(try await gates.pendingMembership(in: team) == nil)
            #expect(await setup.store.inner.createAttempts == 2)
        }
    }
}
