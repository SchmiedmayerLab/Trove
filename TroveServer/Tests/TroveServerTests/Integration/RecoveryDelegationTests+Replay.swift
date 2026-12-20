// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit
import Testing
@testable import TroveServer
import Vapor
import VaporTesting


extension RecoveryDelegationTests {
    enum CreationEvidence: String, CaseIterable, Sendable {
        case matching
        case wrongStudy
        case wrongTeam
        case wrongGrantor
    }

    private static func append(
        _ request: RecoveryDelegationRevocation,
        effect: RecoveryDelegationEffect,
        sequence: UInt64,
        gates: RecoveryGateRepository,
        store: JournalTestStore
    ) async throws -> Data {
        let reservation = try RecoveryJournalReservation(
            binding: gates.writer, sequence: sequence, operationID: UUID(), scopes: request.scopes, operation: .delegation(request)
        )
        let result = try RecoveryJournalResult(reservation: reservation, outcome: .delegationRevoked(effect))
        try await store.inject(key: gates.writer.prefix + "reservations/\(sequence)", record: reservation)
        try await store.inject(key: gates.writer.prefix + "results/\(sequence)", record: result)
        return try RecoveryJournalEncoding.digest(RecoveryJournalEncoding.encode(result))
    }

    private static func appendRevocations(
        _ requests: [RecoveryDelegationRevocation], gates: RecoveryGateRepository, store: JournalTestStore
    ) async throws -> [Data] {
        var digests: [Data] = []
        for (offset, request) in requests.enumerated() {
            let effect = RecoveryDelegationEffect(effectiveAtMicroseconds: request.createdAtMicroseconds + Int64(offset) + 1, auditID: UUID())
            let digest = try await append(request, effect: effect, sequence: UInt64(offset + 1), gates: gates, store: store)
            digests.append(digest)
        }
        return digests
    }

    private static func replay(_ fixture: Fixture, gates: RecoveryGateRepository, store: any RecoveryJournalStore) -> RecoveryMembershipReplay {
        .init(gates: gates, store: store, epochStarts: [.init(epoch: 1, firstSequence: 1)], principal: { actor, _ in
            guard actor.subject == "grantor" else { throw RecoveryGateError.missingTarget }
            return fixture.principal
        })
    }

    private static func changed(
        _ request: RecoveryDelegationRevocation, id: UUID, membership: UUID, client: Data
    ) -> RecoveryDelegationRevocation {
        .init(
            teamID: request.teamID,
            studyID: request.studyID,
            delegationID: id,
            membershipID: membership,
            principalID: request.principalID,
            preset: request.preset,
            clientBinding: client,
            createdAtMicroseconds: request.createdAtMicroseconds,
            expiresAtMicroseconds: request.expiresAtMicroseconds
        )
    }

    private static func checkTombstone(
        _ request: RecoveryDelegationRevocation, original: DelegationGrant, on database: any Database
    ) async throws {
        let sql = try #require(database as? any SQLDatabase)
        #expect(try await sql.raw("SELECT id FROM study_delegations WHERE id = \(bind: request.delegationID)").all().isEmpty)
        #expect(try await countRevocation(request.delegationID, on: database) == 1)
        // Even a correctly shaped grant cannot reuse an ID retired by replay.
        await #expect {
            try await sql.raw("""
                INSERT INTO study_delegations (id, study_id, group_id, grantor_membership_id, grantor_issuer, grantor_subject,
                    client_id, preset, created_at, expires_at)
                VALUES (\(bind: request.delegationID), \(bind: original.studyID), \(bind: original.groupID), \(bind: original.grantorMembershipID),
                    \(bind: original.grantor.issuer), \(bind: original.grantor.subject), \(bind: original.clientID), \(bind: original.preset.rawValue),
                    \(bind: original.createdAt), \(bind: original.expiresAt))
                """)
                .run()
        } throws: { error in
            (error as? any DatabaseError)?.isConstraintFailure == true
        }
    }

    @Test
    func repeatReplayRevokesExactGrantAndRetainsMissingDelegationTombstone() async throws {
        let fixture = Fixture()
        try await fixture.withApp { app, gates, accounts in
            let old = try await Self.create(study: fixture.scope.first, token: accounts.grantor, app: app)
            let other = try await Self.create(study: fixture.scope.first, token: accounts.grantor, app: app)
            let request = try await gates.transaction { transaction, _ in
                try await RecoveryDelegationRevocation.capture(old, principalID: fixture.principal, on: transaction)
            }
            let missing = Self.changed(request, id: UUID(), membership: request.membershipID, client: request.clientBinding)
            let omittedMembership = Self.changed(request, id: UUID(), membership: UUID(), client: request.clientBinding)
            let store = JournalTestStore()
            let digests = try await Self.appendRevocations([request, missing, omittedMembership], gates: gates, store: store)
            try await gates.transition(.fence)
            for cut in [UInt64(0), 0, 3] {
                try await Self.replay(fixture, gates: gates, store: store).replay(sealedCut: cut, resultDigests: digests)
                let revoked = try await app.db.transaction { try await DelegationRepository.times(old.id, on: $0).revoked }
                #expect(revoked == request.createdAtMicroseconds + 1)
                #expect(try await Self.countRevocation(old.id, on: app.db) == 1)
                #expect(try await Self.find(other.id, study: other.studyID, app: app)?.revokedAt == nil)
                try await Self.checkTombstone(missing, original: old, on: app.db)
                try await Self.checkTombstone(omittedMembership, original: old, on: app.db)
            }
            let sql = try #require(app.db as? any SQLDatabase)
            await #expect {
                try await sql.raw("UPDATE study_delegations SET revoked_at = NULL WHERE id = \(bind: old.id)").run()
            } throws: { error in
                (error as? any DatabaseError)?.isConstraintFailure == true
            }
            try await gates.transition(.activate)
            #expect(try await Self.read(old, accounts: accounts, app: app).status == .forbidden)
            #expect(try await Self.read(other, accounts: accounts, app: app).status == .ok)
            #expect(try await Self.revoke(old, token: accounts.admin, app: app).status == .ok)
        }
    }

    @Test(arguments: [false, true])
    func sealedCheckpointRequiresOriginalRevocationAndAudit(corruptAudit: Bool) async throws {
        let fixture = Fixture()
        try await fixture.withApp { app, gates, accounts in
            let grant = try await Self.create(study: fixture.scope.first, token: accounts.grantor, app: app)
            let unaffected = try await Self.create(study: fixture.scope.second, token: accounts.grantor, app: app)
            await fixture.store.refuse("results")
            #expect(try await Self.revoke(grant, token: accounts.admin, app: app).status == .serviceUnavailable)
            let pending = try #require(try await gates.pendingStudy(grant.studyID))
            let result = try #require(pending.outbox)
            await fixture.store.refuse(nil)
            #expect(try await Self.revoke(grant, token: accounts.admin, app: app).status == .ok)
            let digest = try RecoveryJournalEncoding.digest(RecoveryJournalEncoding.encode(result))
            let replay = Self.replay(fixture, gates: gates, store: fixture.store)
            try await gates.transition(.fence)
            try await replay.replay(sealedCut: 1, resultDigests: [digest])
            let sql = try #require(app.db as? any SQLDatabase)
            // Simulate inconsistent restored evidence in this isolated fixture, leaving the sealed receipt intact.
            if corruptAudit {
                try await sql.raw("ALTER TABLE audit_events DISABLE TRIGGER audit_events_no_mutation").run()
                try await sql.raw("""
                    UPDATE audit_events SET target_version = 'wrong'
                    WHERE action = 'delegation.revoked' AND target_id = \(bind: grant.id)
                    """)
                    .run()
                try await sql.raw("ALTER TABLE audit_events ENABLE TRIGGER audit_events_no_mutation").run()
            } else {
                try await sql.raw("ALTER TABLE study_delegations DISABLE TRIGGER study_delegations_update_guard").run()
                try await sql.raw("UPDATE study_delegations SET revoked_at = NULL WHERE id = \(bind: grant.id)").run()
                try await sql.raw("ALTER TABLE study_delegations ENABLE ALWAYS TRIGGER study_delegations_update_guard").run()
            }
            await #expect(throws: RecoveryGateError.mismatch) {
                try await replay.replay(sealedCut: 1, resultDigests: [digest])
            }
            #expect(try await Self.find(unaffected.id, study: unaffected.studyID, app: app)?.revokedAt == nil)
        }
    }

    @Test
    func sealedCheckpointRequiresReplayOmissionTombstone() async throws {
        let fixture = Fixture()
        try await fixture.withApp { app, gates, accounts in
            let grant = try await Self.create(study: fixture.scope.first, token: accounts.grantor, app: app)
            let request = try await gates.transaction { transaction, _ in
                try await RecoveryDelegationRevocation.capture(grant, principalID: fixture.principal, on: transaction)
            }
            let omitted = Self.changed(request, id: UUID(), membership: request.membershipID, client: request.clientBinding)
            let store = JournalTestStore()
            let digests = try await Self.appendRevocations([omitted], gates: gates, store: store)
            let replay = Self.replay(fixture, gates: gates, store: store)
            try await gates.transition(.fence)
            try await replay.replay(sealedCut: 0, resultDigests: digests)
            try await replay.replay(sealedCut: 1, resultDigests: digests)
            let sql = try #require(app.db as? any SQLDatabase)
            try await sql.raw("ALTER TABLE audit_events DISABLE TRIGGER audit_events_no_mutation").run()
            try await sql.raw("DELETE FROM audit_events WHERE action = 'delegation.revoked' AND target_id = \(bind: omitted.delegationID)").run()
            try await sql.raw("ALTER TABLE audit_events ENABLE TRIGGER audit_events_no_mutation").run()
            await #expect(throws: RecoveryGateError.mismatch) {
                try await replay.replay(sealedCut: 1, resultDigests: digests)
            }
            #expect(try await Self.countRevocation(omitted.delegationID, on: app.db) == 0)
            #expect(try await Self.find(grant.id, study: grant.studyID, app: app)?.revokedAt == nil)
        }
    }

    @Test(arguments: CreationEvidence.allCases)
    func omissionRequiresConsistentSurvivingCreation(evidence: CreationEvidence) async throws {
        let fixture = Fixture()
        try await fixture.withApp { app, gates, accounts in
            let grant = try await Self.create(study: fixture.scope.first, token: accounts.grantor, app: app)
            let request = try await gates.transaction { transaction, _ in
                try await RecoveryDelegationRevocation.capture(grant, principalID: fixture.principal, on: transaction)
            }
            let omitted = Self.changed(request, id: UUID(), membership: request.membershipID, client: request.clientBinding)
            let actor = evidence == .wrongGrantor ? AuditActor(issuer: TestApp.researcherIssuer, subject: "member") : grant.grantor
            let study = evidence == .wrongStudy ? fixture.scope.second : request.studyID
            let team = evidence == .wrongTeam ? fixture.scope.other : request.teamID
            try await gates.transaction { transaction, _ in
                try await AuditRepository.recordMutation(.init(
                    context: .init(actor: actor),
                    action: .delegationCreated,
                    scope: .study(studyID: study, groupID: team),
                    target: .init(id: omitted.delegationID)
                ), on: transaction)
            }
            let store = JournalTestStore()
            let digests = try await Self.appendRevocations([omitted], gates: gates, store: store)
            let replay = Self.replay(fixture, gates: gates, store: store)
            try await gates.transition(.fence)
            if evidence == .matching {
                try await replay.replay(sealedCut: 0, resultDigests: digests)
                try await replay.replay(sealedCut: 1, resultDigests: digests)
                try await Self.checkTombstone(omitted, original: grant, on: app.db)
            } else {
                await #expect(throws: RecoveryGateError.mismatch) {
                    try await replay.replay(sealedCut: 0, resultDigests: digests)
                }
                #expect(try await Self.countRevocation(omitted.delegationID, on: app.db) == 0)
            }
            #expect(try await Self.find(grant.id, study: grant.studyID, app: app)?.revokedAt == nil)
        }
    }

    @Test
    func replayRejectsWrongIncarnationAndDuplicateRevocation() async throws {
        let fixture = Fixture()
        try await fixture.withApp { app, gates, accounts in
            let grant = try await Self.create(study: fixture.scope.first, token: accounts.grantor, app: app)
            let request = try await gates.transaction { transaction, _ in
                try await RecoveryDelegationRevocation.capture(grant, principalID: fixture.principal, on: transaction)
            }
            let effect = RecoveryDelegationEffect(effectiveAtMicroseconds: request.createdAtMicroseconds + 1, auditID: UUID())
            let invalid = [
                Self.changed(request, id: request.delegationID, membership: UUID(), client: request.clientBinding),
                Self.changed(request, id: request.delegationID, membership: request.membershipID, client: Data(repeating: 0, count: 32))
            ]
            try await gates.transition(.fence)
            for changed in invalid {
                let store = JournalTestStore()
                let digest = try await Self.append(changed, effect: effect, sequence: 1, gates: gates, store: store)
                await #expect(throws: RecoveryGateError.mismatch) {
                    try await Self.replay(fixture, gates: gates, store: store).replay(sealedCut: 0, resultDigests: [digest])
                }
                #expect(try await Self.find(grant.id, study: grant.studyID, app: app)?.revokedAt == nil)
                #expect(try await Self.countRevocation(grant.id, on: app.db) == 0)
            }
            let duplicate = JournalTestStore()
            let later = RecoveryDelegationEffect(effectiveAtMicroseconds: effect.effectiveAtMicroseconds + 1, auditID: UUID())
            let digests = [
                try await Self.append(request, effect: effect, sequence: 1, gates: gates, store: duplicate),
                try await Self.append(request, effect: later, sequence: 2, gates: gates, store: duplicate)
            ]
            await #expect(throws: RecoveryJournalError.invalidRecord) {
                try await Self.replay(fixture, gates: gates, store: duplicate).replay(sealedCut: 0, resultDigests: digests)
            }
            #expect(try await Self.find(grant.id, study: grant.studyID, app: app)?.revokedAt == nil)
        }
    }
}
