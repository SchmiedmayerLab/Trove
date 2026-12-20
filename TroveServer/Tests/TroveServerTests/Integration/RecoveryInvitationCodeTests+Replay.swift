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


extension RecoveryInvitationCodeTests {
    static func append(
        _ request: RecoveryInvitationCode,
        effect: RecoveryInvitationCodeEffect,
        sequence: UInt64,
        writer: RecoveryJournalBinding,
        store: any RecoveryJournalStore
    ) async throws -> Data {
        try await appendRestriction(
            .invitationCode(request),
            scopes: request.scopes,
            outcome: .invitationCodeRetired(effect),
            sequence: sequence,
            destination: (writer, store)
        )
    }

    static func appendRestriction(
        _ operation: RecoveryRestriction,
        scopes: RecoveryJournalScopes,
        outcome: RecoveryJournalResult.Outcome,
        sequence: UInt64,
        destination: (writer: RecoveryJournalBinding, store: any RecoveryJournalStore)
    ) async throws -> Data {
        let reservation = try RecoveryJournalReservation(
            binding: destination.writer, sequence: sequence, operationID: UUID(), scopes: scopes, operation: operation
        )
        let result = try RecoveryJournalResult(reservation: reservation, outcome: outcome)
        try await destination.store.createIfAbsent(key: destination.writer.prefix + "reservations/\(sequence)", bytes: RecoveryJournalEncoding.encode(reservation))
        try await destination.store.createIfAbsent(key: destination.writer.prefix + "results/\(sequence)", bytes: RecoveryJournalEncoding.encode(result))
        return try RecoveryJournalEncoding.digest(RecoveryJournalEncoding.encode(result))
    }

    static func replay(
        _ fixture: Fixture, gates: RecoveryGateRepository, store: any RecoveryJournalStore
    ) -> RecoveryMembershipReplay {
        .init(gates: gates, store: store, epochStarts: [.init(epoch: 1, firstSequence: 1)], principal: { actor, _ in try fixture.principal(actor) })
    }

    static func redemption(
        fixture: Fixture, code: InvitationCode, participant: UUID, enrollment: UUID, app: Application
    ) async throws -> RecoveryInvitationCode {
        let study = code.$study.id
        // swiftlint:disable:next first_where - Fluent query builder
        let publication = try #require(try await PublishedStudy.query(on: app.db).filter(\.$study.$id == study).first())
        let id = try code.requireID()
        return try .init(
            teamID: fixture.scope.team,
            studyID: study,
            codeID: id,
            createdAtMicroseconds: await RecoveryInvitationCode.codeCreation(id, on: app.db),
            principalID: fixture.participantPrincipal,
            redemption: .init(
                participantID: participant, enrollmentID: enrollment, publicationID: publication.requireID(), revision: publication.revision
            )
        )
    }

    private static func verifyOmittedReplay(
        _ request: RecoveryInvitationCode,
        effect: RecoveryInvitationCodeEffect,
        missing: RecoveryInvitationCode,
        missingEffect: RecoveryInvitationCodeEffect,
        on database: any Database
    ) async throws {
        #expect(try await InvitationCodeRepository.retirement(request.codeID, on: database) == .init(request: request, effect: effect))
        #expect(try await InvitationCodeRepository.retirement(missing.codeID, on: database) == .init(request: missing, effect: missingEffect))
        #expect(try await InvitationCode.find(request.codeID, on: database)?.code == InvitationCode.retiredMarker(request.codeID))
        #expect(try await InvitationCode.find(missing.codeID, on: database) == nil)
        #expect(try await Enrollment.query(on: database).filter(\.$study.$id == request.studyID).count() == 0)
        #expect(try await Self.countAudit(code: request.codeID, on: database) == 1)
        #expect(try await Self.countAudit(code: missing.codeID, on: database) == 1)
        await #expect {
            try await InvitationCode(studyId: missing.studyID, code: "SYNTHETIC", id: missing.codeID).save(on: database)
        } throws: { error in
            (error as? any DatabaseError)?.isConstraintFailure == true
        }
        let redemption = try #require(request.redemption)
        await #expect {
            try await Enrollment(
                participantId: redemption.participantID,
                studyId: request.studyID,
                currentRevision: redemption.revision,
                invitationCodeId: request.codeID
            ).save(on: database)
        } throws: { error in
            (error as? any DatabaseError)?.isConstraintFailure == true
        }
    }

    private static func deletion(_ fixture: Fixture, study: UUID, id: UUID, created: Int64) -> RecoveryInvitationCode {
        .init(
            teamID: fixture.scope.team,
            studyID: study,
            codeID: id,
            createdAtMicroseconds: created,
            principalID: fixture.editorPrincipal,
            redemption: nil
        )
    }

    @Test
    func replayTombstonesMissingCodeAndOmittedRedemptionWithoutInventingEnrollment() async throws {
        let fixture = Fixture()
        try await fixture.withApp { app, gates, accounts in
            let study = fixture.scope.first
            let code = try await Self.code(study: study, token: accounts.editor, app: app)
            let request = try await Self.redemption(fixture: fixture, code: code, participant: accounts.participantID, enrollment: UUID(), app: app)
            let missing = RecoveryInvitationCode(
                teamID: fixture.scope.team,
                studyID: study,
                codeID: UUID(),
                createdAtMicroseconds: request.createdAtMicroseconds,
                principalID: fixture.editorPrincipal,
                redemption: nil
            )
            let store = JournalTestStore()
            let effect = RecoveryInvitationCodeEffect(
                effectiveAtMicroseconds: request.createdAtMicroseconds + 1, auditID: UUID(), endsAtMicroseconds: nil
            )
            let missingEffect = RecoveryInvitationCodeEffect(
                effectiveAtMicroseconds: missing.createdAtMicroseconds + 1, auditID: UUID(), endsAtMicroseconds: nil
            )
            let digests = [
                try await Self.append(request, effect: effect, sequence: 1, writer: gates.writer, store: store),
                try await Self.append(missing, effect: missingEffect, sequence: 2, writer: gates.writer, store: store)
            ]
            try await gates.transition(.fence)
            let replay = Self.replay(fixture, gates: gates, store: store)
            for _ in 0..<2 {
                try await replay.replay(sealedCut: 0, resultDigests: digests)
                try await Self.verifyOmittedReplay(request, effect: effect, missing: missing, missingEffect: missingEffect, on: app.db)
            }
            try await gates.transition(.activate)
            let stale = try await Self.redeem(code.code, study: study, token: accounts.participant, app: app)
            #expect(stale.status != .created)
            #expect(try await Self.create(study: study, token: accounts.editor, app: app).status == .serviceUnavailable)
            #expect(try await Self.create(study: fixture.scope.second, token: accounts.editor, app: app).status == .created)
        }
    }

    @Test
    func deletedCodeReplayBindsItsExactIncarnation() async throws {
        let fixture = Fixture()
        try await fixture.withApp { app, gates, accounts in
            let study = fixture.scope.first
            let code = try await Self.code(study: study, token: accounts.editor, app: app)
            let id = try code.requireID()
            let created = try await RecoveryInvitationCode.codeCreation(id, on: app.db)
            let wrong = Self.deletion(fixture, study: study, id: id, created: created + 1)
            let effect = RecoveryInvitationCodeEffect(effectiveAtMicroseconds: created + 2, auditID: UUID(), endsAtMicroseconds: nil)
            let bad = JournalTestStore()
            let digest = try await Self.append(wrong, effect: effect, sequence: 1, writer: gates.writer, store: bad)
            try await gates.transition(.fence)
            await #expect(throws: RecoveryGateError.mismatch) {
                try await Self.replay(fixture, gates: gates, store: bad).replay(sealedCut: 0, resultDigests: [digest])
            }
            #expect(try await InvitationCodeRepository.retirement(id, on: app.db) == nil)
            let exact = Self.deletion(fixture, study: study, id: id, created: created)
            let store = JournalTestStore()
            let good = try await Self.append(exact, effect: effect, sequence: 1, writer: gates.writer, store: store)
            for _ in 0..<2 {
                try await Self.replay(fixture, gates: gates, store: store).replay(sealedCut: 0, resultDigests: [good])
                #expect(try await InvitationCodeRepository.retirement(id, on: app.db) == .init(request: exact, effect: effect))
                #expect(try await InvitationCode.find(id, on: app.db)?.code == InvitationCode.retiredMarker(id))
                #expect(try await Self.countAudit(code: id, on: app.db) == 1)
            }
            try await gates.transition(.activate)
            #expect(try await Self.redeem(code.code, study: study, token: accounts.participant, app: app).status == .badRequest)
            #expect(try await Self.create(study: study, token: accounts.editor, app: app).status == .created)
        }
    }

    @Test
    func replayPreservesExactAcceptedEnrollmentAndRefusesConflictingDeletion() async throws {
        let fixture = Fixture()
        try await fixture.withApp { app, gates, accounts in
            let study = fixture.scope.first
            let code = try await Self.code(study: study, token: accounts.editor, app: app)
            let enrollment = try Enrollment(
                participantId: accounts.participantID, studyId: study, currentRevision: 1, invitationCodeId: code.requireID()
            )
            try await enrollment.save(on: app.db)
            let id = try enrollment.requireID()
            let request = try await Self.redemption(fixture: fixture, code: code, participant: accounts.participantID, enrollment: id, app: app)
            let (created, end) = try await RecoveryInvitationCode.enrollmentTimes(id, on: app.db)
            let deletion = RecoveryInvitationCode(
                teamID: request.teamID,
                studyID: study,
                codeID: request.codeID,
                createdAtMicroseconds: request.createdAtMicroseconds,
                principalID: fixture.editorPrincipal,
                redemption: nil
            )
            let bad = JournalTestStore()
            let effect = RecoveryInvitationCodeEffect(effectiveAtMicroseconds: created, auditID: UUID(), endsAtMicroseconds: end)
            let badDigest = try await Self.append(deletion, effect: effect, sequence: 1, writer: gates.writer, store: bad)
            try await gates.transition(.fence)
            await #expect(throws: RecoveryGateError.mismatch) {
                try await Self.replay(fixture, gates: gates, store: bad).replay(sealedCut: 0, resultDigests: [badDigest])
            }
            #expect(try await InvitationCodeRepository.retirement(request.codeID, on: app.db) == nil)
            let good = JournalTestStore()
            let digest = try await Self.append(request, effect: effect, sequence: 1, writer: gates.writer, store: good)
            for _ in 0..<2 {
                try await Self.replay(fixture, gates: gates, store: good).replay(sealedCut: 0, resultDigests: [digest])
                let stored = try #require(try await Enrollment.find(id, on: app.db))
                #expect(stored.stateVersion == 1 && stored.$invitationCode.id == request.codeID)
                #expect(stored.withdrawnAt == nil)
                #expect(try await Self.countAudit(code: request.codeID, on: app.db) == 1)
            }
        }
    }
}
