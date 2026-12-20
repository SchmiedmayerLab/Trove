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


extension RecoveryStudyGrantTests {
    private struct ReplayHistory: Sendable {
        let replay: RecoveryMembershipReplay
        let digest: Data
        let effect: RecoveryStudyGrantEffect
    }

    private enum ChainDefect: Equatable {
        case none
        case predecessor
        case cascade
        case emptyCascade
    }

    private struct Chain: Sendable {
        let replay: RecoveryMembershipReplay
        let digests: [Data]
        let secondGrant: UUID
        let thirdGrant: UUID
    }

    private static func replayHistory(
        _ fixture: Fixture, grant: StudyAccessGrantRecord, successor: UUID?, on database: any Database
    ) async throws -> ReplayHistory {
        let gates = RecoveryGateRepository(writer: fixture.scope.writer, database: database)
        let grantedAt = try await RecoveryStudyGrantRestriction.time(grant.id, revoked: false, on: database)
        let request = RecoveryStudyGrantRestriction(
            teamID: grant.groupID,
            studyID: grant.studyID,
            grantID: grant.id,
            membershipID: grant.membershipID,
            principalID: fixture.principal,
            kind: try #require(RecoveryMembershipEffect.GrantRevocation.Kind(rawValue: grant.kind.rawValue)),
            grantedAtMicroseconds: grantedAt,
            replacementMembershipID: successor,
            predecessorStateDigest: successor.map { _ in String(repeating: "a", count: 64) }
        )
        let effect = RecoveryStudyGrantEffect(
            effectiveAtMicroseconds: grantedAt + 1,
            auditID: UUID(),
            replacement: successor.map { _ in
                .init(grantID: UUID(), principalID: fixture.successorPrincipal, grantedAtMicroseconds: grantedAt + 2, auditID: UUID())
            }
        )
        let reservation = try RecoveryJournalReservation(
            binding: gates.writer, sequence: 1, operationID: UUID(), scopes: request.scopes, operation: .studyGrant(request)
        )
        let result = try RecoveryJournalResult(reservation: reservation, outcome: .studyGrantRevoked(effect))
        let store = JournalTestStore()
        try await store.inject(key: gates.writer.prefix + "reservations/1", record: reservation)
        try await store.inject(key: gates.writer.prefix + "results/1", record: result)
        let replay = RecoveryMembershipReplay(
            gates: gates, store: store, epochStarts: [.init(epoch: 1, firstSequence: 1)], principal: { _, _ in fixture.principal }
        )
        return .init(replay: replay, digest: try RecoveryJournalEncoding.digest(RecoveryJournalEncoding.encode(result)), effect: effect)
    }

    private static func insertLateGrant(
        _ kind: AuthContext.StudyGrant, membership: UUID, study: UUID, team: UUID, on database: any Database
    ) async throws -> StudyAccessGrantRecord {
        try await database.transaction { transaction in
            try await TeamRows.useReadCommitted(on: transaction)
            let member = try #require(try await TeamMembershipRepository.lock(membership, in: team, on: transaction))
            return try await StudyAccessRepository.insert(
                kind,
                study: study,
                for: member,
                by: .init(issuer: TestApp.researcherIssuer, subject: "administrator"),
                on: transaction
            )
        }
    }

    private static func appendRestriction(
        _ operation: RecoveryRestriction,
        scopes: RecoveryJournalScopes,
        outcome: RecoveryJournalResult.Outcome,
        sequence: UInt64,
        destination: (writer: RecoveryJournalBinding, store: JournalTestStore)
    ) async throws -> Data {
        let reservation = try RecoveryJournalReservation(
            binding: destination.writer, sequence: sequence, operationID: UUID(), scopes: scopes, operation: operation
        )
        let result = try RecoveryJournalResult(reservation: reservation, outcome: outcome)
        try await destination.store.inject(key: destination.writer.prefix + "reservations/\(sequence)", record: reservation)
        try await destination.store.inject(key: destination.writer.prefix + "results/\(sequence)", record: result)
        return try RecoveryJournalEncoding.digest(RecoveryJournalEncoding.encode(result))
    }

    private static func replacementStep(
        _ predecessor: RecoveryStudyGrantRestriction, next: UUID, principal: UUID
    ) -> RecoveryStudyGrantEffect {
        .init(
            effectiveAtMicroseconds: predecessor.grantedAtMicroseconds + 1,
            auditID: UUID(),
            replacement: .init(
                grantID: next, principalID: principal, grantedAtMicroseconds: predecessor.grantedAtMicroseconds + 2, auditID: UUID()
            )
        )
    }

    private static func chainReplay(_ fixture: Fixture, store: JournalTestStore, on database: any Database) -> RecoveryMembershipReplay {
        RecoveryMembershipReplay(
            gates: .init(writer: fixture.scope.writer, database: database),
            store: store,
            epochStarts: [.init(epoch: 1, firstSequence: 1)],
            principal: { actor, _ in
                switch actor.subject {
                case "member": fixture.principal
                case "successor": fixture.successorPrincipal
                case "third": fixture.thirdPrincipal
                default: throw RecoveryGateError.missingTarget
                }
            }
        )
    }

    private static func chain(
        _ fixture: Fixture, old: StudyAccessGrantRecord, members: Members, defect: ChainDefect, on database: any Database
    ) async throws -> Chain {
        let store = JournalTestStore()
        let writer = fixture.scope.writer
        let time = try await RecoveryStudyGrantRestriction.time(old.id, revoked: false, on: database)
        let first = RecoveryStudyGrantRestriction(
            teamID: old.groupID,
            studyID: old.studyID,
            grantID: old.id,
            membershipID: old.membershipID,
            principalID: fixture.principal,
            kind: .principalInvestigator,
            grantedAtMicroseconds: time,
            replacementMembershipID: members.new,
            predecessorStateDigest: String(repeating: "a", count: 64)
        )
        let secondGrant = UUID()
        let thirdGrant = UUID()
        let firstEffect = replacementStep(first, next: secondGrant, principal: fixture.successorPrincipal)
        let second = RecoveryStudyGrantRestriction(
            teamID: old.groupID,
            studyID: old.studyID,
            grantID: defect == .predecessor ? UUID() : secondGrant,
            membershipID: members.new,
            principalID: fixture.successorPrincipal,
            kind: .principalInvestigator,
            grantedAtMicroseconds: try #require(firstEffect.replacement).grantedAtMicroseconds,
            replacementMembershipID: members.third,
            predecessorStateDigest: String(repeating: "b", count: 64)
        )
        let secondEffect = replacementStep(second, next: thirdGrant, principal: fixture.thirdPrincipal)
        let firstDigest = try await appendRestriction(
            .studyGrant(first), scopes: first.scopes, outcome: .studyGrantRevoked(firstEffect), sequence: 1, destination: (writer, store)
        )
        let secondDigest = try await appendRestriction(
            .studyGrant(second), scopes: second.scopes, outcome: .studyGrantRevoked(secondEffect), sequence: 2, destination: (writer, store)
        )
        let thirdDigest = try await appendRemoval(
            fixture,
            membership: members.third,
            grant: defect == .emptyCascade ? nil : (defect == .cascade ? UUID() : thirdGrant),
            time: try #require(secondEffect.replacement).grantedAtMicroseconds + 1,
            store: store
        )
        let replay = Self.chainReplay(fixture, store: store, on: database)
        return .init(replay: replay, digests: [firstDigest, secondDigest, thirdDigest], secondGrant: secondGrant, thirdGrant: thirdGrant)
    }

    private static func appendRemoval(
        _ fixture: Fixture, membership: UUID, grant: UUID?, time: Int64, store: JournalTestStore
    ) async throws -> Data {
        let grants: [RecoveryMembershipEffect.GrantRevocation] = grant.map {
            [.init(studyID: fixture.scope.first, grantID: $0, kind: .principalInvestigator, effectiveAtMicroseconds: time, auditID: UUID())]
        } ?? []
        let request = RecoveryMembershipOperation(
            action: .remove,
            teamID: fixture.scope.team,
            membershipID: membership,
            principalID: fixture.thirdPrincipal,
            predecessorRole: .researcher,
            predecessorVersion: 1,
            grantIDs: grants.map(\.grantID)
        )
        let effect = RecoveryMembershipEffect(
            state: .removed,
            resultingVersion: 2,
            effectiveAtMicroseconds: time,
            auditID: UUID(),
            invitations: [],
            grants: grants
        )
        return try await appendRestriction(
            .membership(request),
            scopes: .init(read: [], write: [.team(fixture.scope.team)] + grants.map { .study(team: fixture.scope.team, study: $0.studyID) }),
            outcome: .restricted(effect),
            sequence: 3,
            destination: (fixture.scope.writer, store)
        )
    }

    @Test
    func consecutiveReplacementReplayAndMembershipCascadeRecognizeOnlyEarlierOmittedSuccessors() async throws {
        let fixture = Fixture()
        try await fixture.withApp { app, gates, members in
            let study = fixture.scope.first
            let old = try await Self.grant(.principalInvestigator, member: members.old, study: study, admin: members.admin, app: app)
            try await gates.transition(.fence)
            let bad = try await Self.chain(fixture, old: old, members: members, defect: .predecessor, on: app.db)
            await #expect(throws: RecoveryGateError.missingTarget) {
                try await bad.replay.replay(sealedCut: 0, resultDigests: bad.digests)
            }
            #expect(try await StudyAccessRepository.active(study: study, on: app.db).map(\.id) == [old.id])
            let badCascade = try await Self.chain(fixture, old: old, members: members, defect: .cascade, on: app.db)
            await #expect(throws: RecoveryGateError.mismatch) {
                try await badCascade.replay.replay(sealedCut: 0, resultDigests: badCascade.digests)
            }
            #expect(try await StudyAccessRepository.active(study: study, on: app.db).map(\.id) == [old.id])
            let emptyCascade = try await Self.chain(fixture, old: old, members: members, defect: .emptyCascade, on: app.db)
            await #expect(throws: RecoveryGateError.mismatch) {
                try await emptyCascade.replay.replay(sealedCut: 0, resultDigests: emptyCascade.digests)
            }
            #expect(try await StudyAccessRepository.active(study: study, on: app.db).map(\.id) == [old.id])
            #expect(try await TeamMembershipRepository.find(members.third, in: fixture.scope.team, on: app.db)?.removedAt == nil)
            let good = try await Self.chain(fixture, old: old, members: members, defect: .none, on: app.db)
            for _ in 0..<2 {
                try await good.replay.replay(sealedCut: 0, resultDigests: good.digests)
                #expect(try await StudyAccessRepository.active(study: study, on: app.db).isEmpty)
                #expect(try await StudyAccessRepository.find(good.secondGrant, study: study, on: app.db) == nil)
                #expect(try await StudyAccessRepository.find(good.thirdGrant, study: study, on: app.db) == nil)
                #expect(try await TeamMembershipRepository.find(members.third, in: fixture.scope.team, on: app.db)?.removedAt != nil)
            }
            let sql = try #require(app.db as? any SQLDatabase)
            #expect(try await sql.raw("SELECT operation_id FROM recovery_operations WHERE sealed").all().count == 3)
            for grant in [old.id, good.secondGrant, good.thirdGrant] {
                #expect(try await sql.raw("""
                    SELECT id FROM audit_events WHERE target_id = \(bind: grant) AND action = 'study.access.revoked'
                    """)
                    .all().count == 1)
            }
        }
    }

    @Test
    func studyRestrictionRejectsWiderScopesAndUnboundReplacement() throws {
        let team = UUID()
        let study = UUID()
        let request = RecoveryStudyGrantRestriction(
            teamID: team,
            studyID: study,
            grantID: UUID(),
            membershipID: UUID(),
            principalID: UUID(),
            kind: .dataReader,
            grantedAtMicroseconds: 100,
            replacementMembershipID: nil,
            predecessorStateDigest: nil
        )
        let writer = RecoveryJournalBinding(environmentID: UUID(), datasetGeneration: UUID(), writerEpoch: 1)
        #expect(throws: RecoveryJournalError.invalidRecord) {
            try RecoveryJournalReservation(
                binding: writer,
                sequence: 1,
                operationID: UUID(),
                scopes: .init(read: [], write: [.team(team), .study(team: team, study: study)]),
                operation: .studyGrant(request)
            )
        }
        let reservation = try RecoveryJournalReservation(
            binding: writer, sequence: 1, operationID: UUID(), scopes: request.scopes, operation: .studyGrant(request)
        )
        #expect(throws: RecoveryJournalError.invalidRecord) {
            try RecoveryJournalResult(reservation: reservation, outcome: .studyGrantRevoked(.init(
                effectiveAtMicroseconds: 99, auditID: UUID(), replacement: nil
            )))
        }
        #expect(throws: RecoveryJournalError.invalidRecord) {
            try RecoveryJournalResult(reservation: reservation, outcome: .studyGrantRevoked(.init(
                effectiveAtMicroseconds: 101,
                auditID: UUID(),
                replacement: .init(grantID: UUID(), principalID: UUID(), grantedAtMicroseconds: 101, auditID: UUID())
            )))
        }
    }

    @Test(arguments: [false, true])
    func staleReplayRevokesOnlyOriginalGrantAndNeverCreatesReplacement(replacingPI: Bool) async throws {
        let fixture = Fixture()
        try await fixture.withApp { app, gates, members in
            let study = fixture.scope.first
            let kind: Components.Schemas.StudyGrant = replacingPI ? .principalInvestigator : .dataReader
            let old = try await Self.grant(kind, member: members.old, study: study, admin: members.admin, app: app)
            let sibling = try await Self.grant(
                kind, member: members.old, study: fixture.scope.second, admin: members.admin, app: app
            )
            let history = try await Self.replayHistory(fixture, grant: old, successor: replacingPI ? members.new : nil, on: app.db)
            let (replay, digest, effect) = (history.replay, history.digest, history.effect)
            await #expect(throws: RecoveryGateError.inactive) { try await replay.replay(sealedCut: 0, resultDigests: [digest]) }
            try await gates.transition(.fence)
            let wrong = RecoveryMembershipReplay(
                gates: replay.gates, store: replay.store, epochStarts: replay.epochStarts, principal: { _, _ in UUID() }
            )
            await #expect(throws: RecoveryGateError.missingTarget) { try await wrong.replay(sealedCut: 0, resultDigests: [digest]) }
            try await TaskCompletionFixture.failAudit(.studyAccessRevoked, on: app)
            await #expect(throws: (any Error).self) { try await replay.replay(sealedCut: 0, resultDigests: [digest]) }
            #expect(try await StudyAccessRepository.find(old.id, study: study, on: app.db)?.revokedAt == nil)
            let sql = try #require(app.db as? any SQLDatabase)
            #expect(try await sql.raw("SELECT operation_id FROM recovery_operations").all().isEmpty)
            try await sql.raw("DROP TRIGGER reject_task_audit ON audit_events").run()
            try await replay.replay(sealedCut: 0, resultDigests: [digest])
            #expect(try await StudyAccessRepository.active(study: study, on: app.db).isEmpty)
            if let replacement = effect.replacement {
                #expect(try await StudyAccessRepository.find(replacement.grantID, study: study, on: app.db) == nil)
            }
            let late = try await Self.insertLateGrant(
                old.kind, membership: replacingPI ? members.new : members.old, study: study, team: fixture.scope.team, on: app.db
            )
            try await replay.replay(sealedCut: 0, resultDigests: [digest])
            #expect(try await StudyAccessRepository.active(study: study, on: app.db).map(\.id) == [late.id])
            #expect(try await StudyAccessRepository.active(study: fixture.scope.second, on: app.db).map(\.id) == [sibling.id])
            #expect(try await sql.raw("SELECT id FROM audit_events WHERE correlation_id = \(bind: effect.auditID)").all().count == 1)
        }
    }
}
