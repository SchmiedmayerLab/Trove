// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit
import Testing
@testable import TroveServer
import Vapor


@Suite(.enabled(if: Environment.get("TROVE_TEST_POSTGRES_PORT") != nil, "Requires isolated PostgreSQL"))
struct RecoveryMembershipReplayTests {
    private struct Fixture: Sendable {
        let gate = RecoveryGateTests.Fixture()
        let store = JournalTestStore()
        let principal = UUID()

        func replay(_ gates: RecoveryGateRepository) -> RecoveryMembershipReplay {
            RecoveryMembershipReplay(
                gates: gates,
                store: store,
                epochStarts: [.init(epoch: 1, firstSequence: 1)],
                principal: { actor, _ in
                    guard actor == AuditActor(issuer: TestApp.researcherIssuer, subject: "member") else {
                        throw RecoveryGateError.missingTarget
                    }
                    return principal
                }
            )
        }

        func append(
            member: UUID, effect: RecoveryMembershipEffect, sequence: UInt64 = 1, role: RecoveryMembershipOperation.Role = .admin
        ) async throws -> Data {
            let operation = RecoveryMembershipOperation(
                action: effect.state == .removed ? .remove : .demoteAdministrator,
                teamID: gate.team,
                membershipID: member,
                principalID: principal,
                predecessorRole: role,
                predecessorVersion: effect.resultingVersion - 1,
                invitationIDs: effect.invitations.map(\.invitationID),
                grantIDs: effect.grants.map(\.grantID)
            )
            let studies = Set(effect.grants.map { RecoveryScopeID.study(team: gate.team, study: $0.studyID) })
            let reservation = try RecoveryJournalReservation(
                binding: gate.writer,
                sequence: sequence,
                operationID: UUID(),
                scopes: .init(read: [], write: [.team(gate.team)] + Array(studies)),
                operation: operation
            )
            let result = try RecoveryJournalResult(reservation: reservation, outcome: .restricted(effect))
            try await store.inject(key: gate.writer.prefix + "reservations/\(sequence)", record: reservation)
            try await store.inject(key: gate.writer.prefix + "results/\(sequence)", record: result)
            return try RecoveryJournalEncoding.digest(RecoveryJournalEncoding.encode(result))
        }

        func demotion() throws -> RecoveryMembershipEffect {
            .init(
                state: .researcher,
                resultingVersion: 2,
                effectiveAtMicroseconds: try GroupService.microseconds(Date()),
                auditID: UUID(),
                invitations: [],
                grants: []
            )
        }
    }

    private static func removal(
        invitation: UUID, grants: [StudyAccessGrantRecord], wrongKind: Bool = false
    ) throws -> RecoveryMembershipEffect {
        let time = try GroupService.microseconds(Date())
        let revoked = try grants.map { grant in
            let kind = try #require(RecoveryMembershipEffect.GrantRevocation.Kind(rawValue: grant.kind.rawValue))
            return RecoveryMembershipEffect.GrantRevocation(
                studyID: grant.studyID,
                grantID: grant.id,
                kind: wrongKind ? .auditReader : kind,
                effectiveAtMicroseconds: time,
                auditID: UUID()
            )
        }
        return .init(
            state: .removed,
            resultingVersion: 2,
            effectiveAtMicroseconds: time,
            auditID: UUID(),
            invitations: [.init(invitationID: invitation, effectiveAtMicroseconds: time, auditID: UUID())],
            grants: revoked
        )
    }

    private static func verify(_ effect: RecoveryMembershipEffect, on database: any Database) async throws {
        let sql = try #require(database as? any SQLDatabase)
        for id in [effect.auditID] + effect.invitations.map(\.auditID) + effect.grants.map(\.auditID) {
            #expect(try await sql.raw("SELECT id FROM audit_events WHERE correlation_id = \(bind: id)").all().count == 1)
        }
        let row = try #require(try await sql.raw("SELECT outbox FROM recovery_operations WHERE candidate = 1 AND sealed").first())
        let bytes = try row.decode(column: "outbox", as: Data.self)
        let result = try RecoveryJournalEncoding.decode(RecoveryJournalResult.self, from: bytes)
        #expect(result.outcome == .restricted(effect))
        #expect(try await sql.raw("SELECT singleton FROM recovery_environment WHERE active").all().isEmpty)
        #expect(try await sql.raw("SELECT id FROM team_invitations WHERE revoked_at IS NULL").all().count == 1)
    }

    @Test
    func replayTwiceAndPreserveOnlyCheckpointedRegrant() async throws {
        let fixture = Fixture()
        let id = UUID()
        let team = fixture.gate.team
        let created = Date().addingTimeInterval(-60)
        let effect = try fixture.demotion()
        let digest = try await fixture.append(member: id, effect: effect)
        for _ in 0..<2 {
            try await TestApp.withApp(token: .none, repeatableReadDefault: true) { app, _ in
                let gates = try await fixture.gate.install(on: app)
                let sql = try #require(app.db as? any SQLDatabase)
                try await sql.raw("""
                    INSERT INTO team_memberships (id, group_id, member_issuer, member_subject, role, created_at, updated_at)
                    VALUES (\(bind: id), \(bind: team), \(bind: TestApp.researcherIssuer), 'member', 'admin', \(bind: created), \(bind: created))
                    """)
                    .run()
                let replay = fixture.replay(gates)
                await #expect(throws: RecoveryGateError.inactive) { try await replay.replay(sealedCut: 0, resultDigests: [digest]) }
                try await gates.transition(.fence)
                for _ in 0..<2 {
                    try await replay.replay(sealedCut: 0, resultDigests: [digest])
                    let member = try #require(try await TeamMembershipRepository.find(id, in: team, on: app.db))
                    #expect(member.role == .researcher && member.version == 2)
                    #expect(try GroupService.microseconds(member.updatedAt) == effect.effectiveAtMicroseconds)
                    #expect(try await sql.raw("SELECT id FROM audit_events WHERE correlation_id = \(bind: effect.auditID)").all().count == 1)
                }
                try await app.db.transaction { transaction in
                    let member = try #require(try await TeamMembershipRepository.lock(id, in: team, on: transaction))
                    _ = try await TeamMembershipRepository.setRole(.admin, of: member, on: transaction)
                }
                await #expect(throws: RecoveryGateError.mismatch) { try await replay.replay(sealedCut: 0, resultDigests: [digest]) }
                try await replay.replay(sealedCut: 1, resultDigests: [digest])
                let newer = try #require(try await TeamMembershipRepository.find(id, in: team, on: app.db))
                #expect(newer.role == .admin && newer.version == 3)
            }
        }
    }

    @Test
    func exactCascadeOrAtomicRollback() async throws {
        let fixture = Fixture()
        let team = fixture.gate.team
        let other = fixture.gate.other
        try await TestApp.withApp(token: .none) { app, _ in
            let gates = try await fixture.gate.install(on: app)
            try await TeamFixtures.assign(["/Test Group/admin", "/Test Group/data-reader", "/Other/admin"], to: "member")
            let id = try await TeamFixtures.membership(of: "member", in: team, on: app.db)
            let sibling = try await TeamFixtures.membership(of: "member", in: other, on: app.db)
            let invited = try await TeamFixtures.invite("member", identity: "member@example.test", to: team, on: app.db)
            let grants = try await StudyAccessRepository.active(membership: id, on: app.db)
            #expect(!grants.isEmpty)
            let replay = fixture.replay(gates)
            try await gates.transition(.fence)
            let wrong = try Self.removal(invitation: invited, grants: grants, wrongKind: true)
            let bad = try await fixture.append(member: id, effect: wrong)
            await #expect(throws: RecoveryGateError.mismatch) { try await replay.replay(sealedCut: 0, resultDigests: [bad]) }
            #expect(try await TeamInvitationRepository.find(invited, in: team, on: app.db)?.revokedAt == nil)
            #expect(try await StudyAccessRepository.active(membership: id, on: app.db).count == grants.count)
            let effect = try Self.removal(invitation: invited, grants: grants)
            let digest = try await fixture.append(member: id, effect: effect)
            for _ in 0..<2 {
                try await replay.replay(sealedCut: 0, resultDigests: [digest])
                let member = try #require(try await TeamMembershipRepository.find(id, in: team, on: app.db))
                #expect(member.removedAt != nil && member.version == 2)
                #expect(try await TeamInvitationRepository.find(invited, in: team, on: app.db)?.revokedAt != nil)
                #expect(try await StudyAccessRepository.active(membership: id, on: app.db).isEmpty)
                let preserved = try #require(try await TeamMembershipRepository.find(sibling, in: other, on: app.db))
                #expect(preserved.removedAt == nil && preserved.role == .admin && preserved.version == 1)
                try await Self.verify(effect, on: app.db)
            }
        }
    }
}


extension RecoveryMembershipReplayTests {
    @Test
    func refusesUnprovenTailAndUnknownIncarnationWithoutPartialEffects() async throws {
        let fixture = Fixture()
        let team = fixture.gate.team
        let prefix = fixture.gate.writer.prefix
        try await TestApp.withApp(token: .none) { app, _ in
            let gates = try await fixture.gate.install(on: app)
            try await TeamFixtures.assign(["/Test Group/admin"], to: "member")
            let id = try await TeamFixtures.membership(of: "member", in: team, on: app.db)
            try await gates.transition(.fence)
            let replay = fixture.replay(gates)
            let second = try await fixture.append(member: UUID(), effect: fixture.demotion(), sequence: 2)
            await #expect(throws: RecoveryJournalError.incompleteHistory) {
                try await replay.replay(sealedCut: 0, resultDigests: [second])
            }
            let first = try await fixture.append(member: id, effect: fixture.demotion())
            let digests = [first, second]
            await #expect(throws: RecoveryJournalError.conflictingBytes) {
                try await replay.replay(sealedCut: 0, resultDigests: [second, first])
            }
            await #expect(throws: RecoveryGateError.mismatch) { try await replay.replay(sealedCut: 1, resultDigests: digests) }
            await #expect(throws: RecoveryGateError.missingTarget) { try await replay.replay(sealedCut: 0, resultDigests: digests) }
            await fixture.store.remove(key: prefix + "results/2")
            await #expect(throws: RecoveryJournalError.incompleteHistory) { try await replay.replay(sealedCut: 0, resultDigests: digests) }
            await fixture.store.inject(key: prefix + "results/2", bytes: Data("{}".utf8))
            await #expect(throws: RecoveryJournalError.invalidRecord) { try await replay.replay(sealedCut: 0, resultDigests: digests) }
            let member = try #require(try await TeamMembershipRepository.find(id, in: team, on: app.db))
            #expect(member.role == .admin && member.version == 1)
            let sql = try #require(app.db as? any SQLDatabase)
            #expect(try await sql.raw("SELECT operation_id FROM recovery_operations").all().isEmpty)
            #expect(try await sql.raw("SELECT id FROM audit_events WHERE actor_subject = 'membership-replay'").all().isEmpty)
        }
    }

    @Test
    func wrongGenerationCannotSupplyEvenCanonicalBytes() async throws {
        let fixture = Fixture()
        let foreign = Fixture()
        try await TestApp.withApp(token: .none) { app, _ in
            let gates = try await fixture.gate.install(on: app)
            try await gates.transition(.fence)
            let digest = try await foreign.append(member: UUID(), effect: foreign.demotion())
            for key in ["reservations/1", "results/1"] {
                let bytes = try #require(try await foreign.store.read(key: foreign.gate.writer.prefix + key))
                await fixture.store.inject(key: fixture.gate.writer.prefix + key, bytes: bytes)
            }
            await #expect(throws: RecoveryJournalError.wrongBinding) {
                try await fixture.replay(gates).replay(sealedCut: 0, resultDigests: [digest])
            }
        }
    }

    @Test
    func laterMembershipRequiresItsOwnQualifiedCheckpoint() async throws {
        let fixture = Fixture()
        let team = fixture.gate.team
        try await TestApp.withApp(token: .none) { app, _ in
            let gates = try await fixture.gate.install(on: app)
            try await TeamFixtures.assign(["/Test Group/admin"], to: "member")
            let id = try await TeamFixtures.membership(of: "member", in: team, on: app.db)
            let invited = try await TeamFixtures.invite("member", identity: "member@example.test", to: team, on: app.db)
            let digest = try await fixture.append(member: id, effect: Self.removal(invitation: invited, grants: []))
            try await gates.transition(.fence)
            let replay = fixture.replay(gates)
            try await replay.replay(sealedCut: 0, resultDigests: [digest])
            let newer = try await app.db.transaction { transaction in
                try await TeamMembershipRepository.insert(
                    .init(issuer: TestApp.researcherIssuer, subject: "member"), role: .researcher, in: team, at: Date(), on: transaction
                )
            }
            #expect(id != newer.id)
            await #expect(throws: RecoveryGateError.mismatch) { try await replay.replay(sealedCut: 0, resultDigests: [digest]) }
            try await replay.replay(sealedCut: 1, resultDigests: [digest])
            #expect(try await TeamFixtures.membership(of: "member", in: team, on: app.db) == newer.id)
            #expect(try await TeamMembershipRepository.find(id, in: team, on: app.db)?.removedAt != nil)
        }
    }

    @Test
    func verifiesTheSealedPrefixBeforeApplyingTheNextVersion() async throws {
        let fixture = Fixture()
        let team = fixture.gate.team
        try await TestApp.withApp(token: .none) { app, _ in
            let gates = try await fixture.gate.install(on: app)
            try await TeamFixtures.assign(["/Test Group/admin"], to: "member")
            let id = try await TeamFixtures.membership(of: "member", in: team, on: app.db)
            try await gates.transition(.fence)
            let replay = fixture.replay(gates)
            let demotion = try fixture.demotion()
            let first = try await fixture.append(member: id, effect: demotion)
            try await replay.replay(sealedCut: 0, resultDigests: [first])
            let removal = RecoveryMembershipEffect(
                state: .removed,
                resultingVersion: 3,
                effectiveAtMicroseconds: try GroupService.microseconds(Date()),
                auditID: UUID(),
                invitations: [],
                grants: []
            )
            let second = try await fixture.append(member: id, effect: removal, sequence: 2, role: .researcher)
            let original = try #require(try await fixture.store.read(key: fixture.gate.writer.prefix + "reservations/1"))
            let result = try #require(try await fixture.store.read(key: fixture.gate.writer.prefix + "results/1"))
            let fork = try await fixture.append(member: id, effect: demotion)
            await #expect(throws: RecoveryJournalError.conflictingBytes) {
                try await replay.replay(sealedCut: 1, resultDigests: [fork, second])
            }
            #expect(try await TeamMembershipRepository.find(id, in: team, on: app.db)?.removedAt == nil)
            await fixture.store.inject(key: fixture.gate.writer.prefix + "reservations/1", bytes: original)
            await fixture.store.inject(key: fixture.gate.writer.prefix + "results/1", bytes: result)
            try await replay.replay(sealedCut: 1, resultDigests: [first, second])
            try await replay.replay(sealedCut: 0, resultDigests: [first, second])
            let member = try #require(try await TeamMembershipRepository.find(id, in: team, on: app.db))
            #expect(member.removedAt != nil && member.version == 3 && member.role == .researcher)
        }
    }
}


extension RecoveryMembershipReplayTests {
    private static func replaceInvitation(
        _ id: UUID, creator: String, on sql: any SQLDatabase, identity: String? = nil, revoker: String? = nil
    ) async throws {
        let inserted = try await sql.raw("""
            WITH original AS (DELETE FROM team_invitations WHERE id = \(bind: id) RETURNING *)
            INSERT INTO team_invitations (id, group_id, identity_kind, identity, role, created_by_issuer, created_by_subject,
                created_at, expires_at, revoked_at, revoked_by_issuer, revoked_by_subject)
            SELECT id, group_id, identity_kind, COALESCE(\(bind: identity), identity), role, created_by_issuer, \(bind: creator),
                created_at, expires_at, revoked_at, revoked_by_issuer, COALESCE(\(bind: revoker), revoked_by_subject) FROM original RETURNING id
            """)
            .all()
        try #require(inserted.count == 1)
    }

    @Test
    func pendingRemovalCannotMaskUncheckpointedPromotion() async throws {
        let fixture = Fixture()
        let team = fixture.gate.team
        try await TestApp.withApp(token: .none) { app, _ in
            let gates = try await fixture.gate.install(on: app)
            try await TeamFixtures.assign(["/Test Group/admin"], to: "member")
            let id = try await TeamFixtures.membership(of: "member", in: team, on: app.db)
            try await gates.transition(.fence)
            let replay = fixture.replay(gates)
            let first = try await fixture.append(member: id, effect: fixture.demotion())
            try await replay.replay(sealedCut: 0, resultDigests: [first])
            let promoted = try await app.db.transaction { transaction in
                let member = try #require(try await TeamMembershipRepository.lock(id, in: team, on: transaction))
                return try await TeamMembershipRepository.setRole(.admin, of: member, on: transaction)
            }
            let removal = RecoveryMembershipEffect(
                state: .removed,
                resultingVersion: 4,
                effectiveAtMicroseconds: try GroupService.microseconds(promoted.updatedAt.addingTimeInterval(1)),
                auditID: UUID(),
                invitations: [],
                grants: []
            )
            let second = try await fixture.append(member: id, effect: removal, sequence: 2)
            await #expect(throws: RecoveryGateError.mismatch) { try await replay.replay(sealedCut: 0, resultDigests: [first, second]) }
            let current = try #require(try await TeamMembershipRepository.find(id, in: team, on: app.db))
            #expect(current.role == .admin && current.version == 3 && current.removedAt == nil)
            let sql = try #require(app.db as? any SQLDatabase)
            #expect(try await sql.raw("SELECT operation_id FROM recovery_operations WHERE candidate = 2").all().isEmpty)
            #expect(try await sql.raw("SELECT id FROM audit_events WHERE correlation_id = \(bind: removal.auditID)").all().isEmpty)
            try await replay.replay(sealedCut: 1, resultDigests: [first, second])
            #expect(try await TeamMembershipRepository.find(id, in: team, on: app.db)?.version == 4)
        }
    }

    @Test(arguments: [true, false])
    func retryRejectsWrongRemovalActor(changeIssuer: Bool) async throws {
        let fixture = Fixture()
        let team = fixture.gate.team
        try await TestApp.withApp(token: .none) { app, _ in
            let gates = try await fixture.gate.install(on: app)
            try await TeamFixtures.assign(["/Test Group/admin"], to: "member")
            let id = try await TeamFixtures.membership(of: "member", in: team, on: app.db)
            let invitation = try await TeamFixtures.invite("member", identity: "member@example.test", to: team, on: app.db)
            let effect = try Self.removal(invitation: invitation, grants: [])
            let digest = try await fixture.append(member: id, effect: effect)
            try await gates.transition(.fence)
            let replay = fixture.replay(gates)
            try await replay.replay(sealedCut: 0, resultDigests: [digest])
            let sql = try #require(app.db as? any SQLDatabase)
            // Model a different restore while preserving the original receipt and audit evidence.
            let inserted = try await sql.raw("""
                WITH original AS (DELETE FROM team_memberships WHERE id = \(bind: id) RETURNING *)
                INSERT INTO team_memberships (id, group_id, member_issuer, member_subject, role, created_at, updated_at,
                    version, removed_at, removed_by_issuer, removed_by_subject)
                SELECT id, group_id, member_issuer, member_subject, role, created_at, updated_at, version, removed_at,
                    CASE WHEN \(bind: changeIssuer) THEN 'other' ELSE removed_by_issuer END,
                    CASE WHEN \(bind: changeIssuer) THEN removed_by_subject ELSE 'other' END FROM original RETURNING id
                """)
                .all()
            try #require(inserted.count == 1)
            await #expect(throws: RecoveryGateError.mismatch) { try await replay.replay(sealedCut: 0, resultDigests: [digest]) }
            try await Self.verify(effect, on: app.db)
        }
    }

    @Test
    func recipientAloneCannotProveCreatorOnDemotionRetry() async throws {
        let fixture = Fixture()
        let team = fixture.gate.team
        try await TestApp.withApp(token: .none) { app, _ in
            let gates = try await fixture.gate.install(on: app)
            try await TeamFixtures.assign(["/Test Group/admin"], to: "member")
            let id = try await TeamFixtures.membership(of: "member", in: team, on: app.db)
            let invitation = try await TeamFixtures.invite("member", identity: "member@example.test", to: team, on: app.db)
            let sql = try #require(app.db as? any SQLDatabase)
            try await Self.replaceInvitation(invitation, creator: "member", on: sql)
            let time = try GroupService.microseconds(Date())
            let effect = RecoveryMembershipEffect(
                state: .researcher,
                resultingVersion: 2,
                effectiveAtMicroseconds: time,
                auditID: UUID(),
                invitations: [.init(invitationID: invitation, effectiveAtMicroseconds: time, auditID: UUID())],
                grants: []
            )
            let digest = try await fixture.append(member: id, effect: effect)
            try await gates.transition(.fence)
            let replay = fixture.replay(gates)
            try await replay.replay(sealedCut: 0, resultDigests: [digest])
            try await replay.replay(sealedCut: 0, resultDigests: [digest])
            try await Self.replaceInvitation(invitation, creator: "inviter", on: sql)
            await #expect(throws: RecoveryGateError.mismatch) { try await replay.replay(sealedCut: 0, resultDigests: [digest]) }
            try await Self.verify(effect, on: app.db)
        }
    }

    @Test(arguments: [true, false])
    func retryRejectsWrongInvitationOwnerOrRevoker(changeOwner: Bool) async throws {
        let fixture = Fixture()
        let team = fixture.gate.team
        try await TestApp.withApp(token: .none) { app, _ in
            let gates = try await fixture.gate.install(on: app)
            try await TeamFixtures.assign(["/Test Group/admin"], to: "member")
            let id = try await TeamFixtures.membership(of: "member", in: team, on: app.db)
            let invitation = try await TeamFixtures.invite("member", identity: "member@example.test", to: team, on: app.db)
            let effect = try Self.removal(invitation: invitation, grants: [])
            let digest = try await fixture.append(member: id, effect: effect)
            try await gates.transition(.fence)
            let replay = fixture.replay(gates)
            try await replay.replay(sealedCut: 0, resultDigests: [digest])
            let sql = try #require(app.db as? any SQLDatabase)
            try await Self.replaceInvitation(
                invitation,
                creator: "inviter",
                on: sql,
                identity: changeOwner ? "unrelated@example.test" : nil,
                revoker: changeOwner ? nil : "other"
            )
            await #expect(throws: RecoveryGateError.mismatch) { try await replay.replay(sealedCut: 0, resultDigests: [digest]) }
            try await Self.verify(effect, on: app.db)
        }
    }
}
