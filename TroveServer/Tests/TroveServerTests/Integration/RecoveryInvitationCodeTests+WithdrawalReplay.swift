// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit
import Testing
@testable import TroveServer
import Vapor
import VaporTesting


extension RecoveryInvitationCodeTests {
    private enum WithdrawalDefect: CaseIterable, Equatable, Sendable {
        case otherParticipant
        case otherPrincipal
        case otherStudy
        case differentStart
        case differentRevision
        case differentPublication
    }

    enum DuplicateRedemption: CaseIterable, Equatable, Sendable {
        case enrollmentID
        case participantStudy
    }

    private static func omittedWithdrawal(
        _ admission: RecoveryInvitationCode,
        effect: RecoveryInvitationCodeEffect,
        otherStudy: UUID,
        defect: WithdrawalDefect? = nil,
        hadConsent: Bool = true
    ) throws -> RecoveryWithdrawal {
        let redemption = try #require(admission.redemption)
        let start = effect.effectiveAtMicroseconds + (defect == .differentStart ? 1 : 0)
        let adoption = RecoveryWithdrawal.Adoption(
            consentID: UUID(),
            publicationID: defect == .differentPublication ? UUID() : redemption.publicationID,
            revision: redemption.revision,
            acceptedAt: start + 2
        )
        let adoptions = defect == .differentRevision || !hadConsent ? [] : [adoption]
        return try .init(
            teamID: admission.teamID,
            studyID: defect == .otherStudy ? otherStudy : admission.studyID,
            participantID: defect == .otherParticipant ? UUID() : redemption.participantID,
            principalID: defect == .otherPrincipal ? UUID() : #require(admission.principalID),
            enrollmentID: redemption.enrollmentID,
            createdAtMicroseconds: start,
            predecessorVersion: Int64(adoptions.count + 1),
            revision: redemption.revision + (defect == .differentRevision ? 1 : 0),
            adoptions: adoptions
        )
    }

    private static func appendWithdrawal(
        _ request: RecoveryWithdrawal,
        effect: RecoveryWithdrawalEffect,
        sequence: UInt64,
        gates: RecoveryGateRepository,
        store: any RecoveryJournalStore
    ) async throws -> Data {
        try await appendRestriction(
            .withdrawal(request), scopes: request.scopes, outcome: .withdrawn(effect), sequence: sequence, destination: (gates.writer, store)
        )
    }

    private static func verifyOmittedWithdrawal(
        _ request: RecoveryWithdrawal, effect: RecoveryWithdrawalEffect, on database: any Database
    ) async throws {
        let sql = try #require(database as? any SQLDatabase)
        #expect(try await Enrollment.find(request.enrollmentID, on: database) == nil)
        #expect(try await sql.raw("""
            SELECT id FROM audit_events WHERE target_id = \(bind: request.enrollmentID) AND correlation_id = \(bind: effect.auditID)
                AND action = 'enrollment.withdrawn' AND actor_subject = 'withdrawal-replay' AND group_id = \(bind: request.teamID)
                AND study_id = \(bind: request.studyID) AND target_version = \(bind: String(effect.resultingVersion))
            """)
            .all().count == 1)
        #expect(try await sql.raw("SELECT id FROM enrollment_consents WHERE enrollment_id = \(bind: request.enrollmentID)").all().isEmpty)
        #expect(try await sql.raw("SELECT id FROM study_data_grants WHERE enrollment_id = \(bind: request.enrollmentID)").all().isEmpty)
        #expect(try await sql.raw("SELECT id FROM task_occurrences WHERE enrollment_id = \(bind: request.enrollmentID)").all().isEmpty)
        #expect(try await sql.raw("SELECT operation_id FROM recovery_operations WHERE sealed").all().count == 2)
        // The historical enrollment ID and the participant/study pair cannot be re-created even with a fresh code or open admission.
        for id in [request.enrollmentID, UUID()] {
            await #expect {
                try await Enrollment(participantId: request.participantID, studyId: request.studyID, currentRevision: request.revision, id: id)
                    .save(on: database)
            } throws: { error in
                (error as? any DatabaseError)?.isConstraintFailure == true
            }
        }
    }

    private static func verifyMissingWithdrawalProof(
        _ admission: RecoveryInvitationCode, accepted: RecoveryInvitationCodeEffect, fixture: Fixture, gates: RecoveryGateRepository
    ) async throws {
        let withdrawal = try Self.omittedWithdrawal(admission, effect: accepted, otherStudy: fixture.scope.second)
        let terminal = RecoveryWithdrawalEffect(
            resultingVersion: withdrawal.predecessorVersion + 1,
            effectiveAtMicroseconds: accepted.effectiveAtMicroseconds + 10,
            auditID: UUID(),
            taskClosureBase: 0
        )
        let store = JournalTestStore()
        let digest = try await Self.appendWithdrawal(withdrawal, effect: terminal, sequence: 1, gates: gates, store: store)
        await #expect(throws: RecoveryGateError.missingTarget) {
            try await Self.replay(fixture, gates: gates, store: store).replay(sealedCut: 0, resultDigests: [digest])
        }
    }

    private static func verifyPostReplayAdmissions(_ fixture: Fixture, accounts: Accounts, app: Application) async throws {
        let study = fixture.scope.first
        let fresh = try await Self.code(study: study, token: accounts.editor, app: app)
        #expect(try await Self.redeem(fresh.code, study: study, token: accounts.participant, app: app).status == .conflict)
        _ = try await PublishedStudyFixtures.createPublishedStudy(on: app.db, studyId: study, revision: 2)
        let open = try await app.sendRequest(.POST, "\(apiBasePath)/participant/studies/\(study)/enrollments") { request in
            request.bearerAuth(accounts.participant)
            try request.encodeJSONBody([String: String]())
        }
        #expect(open.status == .conflict)
        let sibling = try await Self.code(study: fixture.scope.second, token: accounts.editor, app: app)
        #expect(try await Self.redeem(sibling.code, study: fixture.scope.second, token: accounts.participant, app: app).status == .created)
    }

    @Test(arguments: [false, true])
    func orderedOmittedRedemptionAndWithdrawalRetainTerminalRestrictionAcrossReplay(hadConsent: Bool) async throws {
        let fixture = Fixture()
        try await fixture.withApp { app, gates, accounts in
            let study = fixture.scope.first
            let code = try await Self.code(study: study, token: accounts.editor, app: app)
            // An omitted participant can later have a new native ID but still resolves to the same independently mapped principal.
            let participant = hadConsent ? accounts.participantID : UUID()
            let admission = try await Self.redemption(fixture: fixture, code: code, participant: participant, enrollment: UUID(), app: app)
            let accepted = RecoveryInvitationCodeEffect(
                effectiveAtMicroseconds: admission.createdAtMicroseconds + 1, auditID: UUID(), endsAtMicroseconds: nil
            )
            let withdrawal = try Self.omittedWithdrawal(admission, effect: accepted, otherStudy: fixture.scope.second, hadConsent: hadConsent)
            let terminal = RecoveryWithdrawalEffect(
                resultingVersion: withdrawal.predecessorVersion + 1,
                effectiveAtMicroseconds: accepted.effectiveAtMicroseconds + 10,
                auditID: UUID(),
                taskClosureBase: hadConsent ? 3 : 0
            )
            let store = fixture.store
            let digests = [
                try await Self.append(admission, effect: accepted, sequence: 1, writer: gates.writer, store: store),
                try await Self.appendWithdrawal(withdrawal, effect: terminal, sequence: 2, gates: gates, store: store)
            ]
            try await gates.transition(.fence)
            for _ in 0..<2 {
                try await Self.replay(fixture, gates: gates, store: store).replay(sealedCut: 0, resultDigests: digests)
                try await Self.verifyOmittedWithdrawal(withdrawal, effect: terminal, on: app.db)
            }
            try await gates.transition(.activate)
            try await Self.verifyPostReplayAdmissions(fixture, accounts: accounts, app: app)
        }
    }

    @Test
    func omittedWithdrawalRejectsInconsistentPredecessorOrAbsentProof() async throws {
        let fixture = Fixture()
        try await fixture.withApp { app, gates, accounts in
            let study = fixture.scope.first
            let code = try await Self.code(study: study, token: accounts.editor, app: app)
            let admission = try await Self.redemption(fixture: fixture, code: code, participant: accounts.participantID, enrollment: UUID(), app: app)
            let accepted = RecoveryInvitationCodeEffect(
                effectiveAtMicroseconds: admission.createdAtMicroseconds + 1, auditID: UUID(), endsAtMicroseconds: nil
            )
            try await gates.transition(.fence)
            for defect in WithdrawalDefect.allCases {
                let withdrawal = try Self.omittedWithdrawal(admission, effect: accepted, otherStudy: fixture.scope.second, defect: defect)
                let terminal = RecoveryWithdrawalEffect(
                    resultingVersion: withdrawal.predecessorVersion + 1,
                    effectiveAtMicroseconds: accepted.effectiveAtMicroseconds + 10,
                    auditID: UUID(),
                    taskClosureBase: 0
                )
                let store = JournalTestStore()
                let digests = [
                    try await Self.append(admission, effect: accepted, sequence: 1, writer: gates.writer, store: store),
                    try await Self.appendWithdrawal(withdrawal, effect: terminal, sequence: 2, gates: gates, store: store)
                ]
                await #expect(throws: RecoveryGateError.mismatch) {
                    try await Self.replay(fixture, gates: gates, store: store).replay(sealedCut: 0, resultDigests: digests)
                }
                #expect(try await InvitationCodeRepository.retirement(admission.codeID, on: app.db) == nil)
                #expect(try await Self.countAudit(code: admission.codeID, on: app.db) == 0)
            }
            try await Self.verifyMissingWithdrawalProof(admission, accepted: accepted, fixture: fixture, gates: gates)
        }
    }

    @Test(arguments: DuplicateRedemption.allCases)
    func duplicateOmittedRedemptionsAreRejectedBeforeReplay(duplicate: DuplicateRedemption) async throws {
        let fixture = Fixture()
        try await fixture.withApp { app, gates, accounts in
            let first = try await Self.code(study: fixture.scope.first, token: accounts.editor, app: app)
            let secondStudy = duplicate == .participantStudy ? fixture.scope.first : fixture.scope.second
            let second = try await Self.code(study: secondStudy, token: accounts.editor, app: app)
            let enrollment = UUID()
            let firstRequest = try await Self.redemption(
                fixture: fixture, code: first, participant: accounts.participantID, enrollment: enrollment, app: app
            )
            let secondRequest = try await Self.redemption(
                fixture: fixture,
                code: second,
                participant: accounts.participantID,
                enrollment: duplicate == .enrollmentID ? enrollment : UUID(),
                app: app
            )
            let firstEffect = RecoveryInvitationCodeEffect(
                effectiveAtMicroseconds: firstRequest.createdAtMicroseconds + 1, auditID: UUID(), endsAtMicroseconds: nil
            )
            let secondEffect = RecoveryInvitationCodeEffect(
                effectiveAtMicroseconds: secondRequest.createdAtMicroseconds + 1, auditID: UUID(), endsAtMicroseconds: nil
            )
            let store = JournalTestStore()
            let digests = [
                try await Self.append(firstRequest, effect: firstEffect, sequence: 1, writer: gates.writer, store: store),
                try await Self.append(secondRequest, effect: secondEffect, sequence: 2, writer: gates.writer, store: store)
            ]
            try await gates.transition(.fence)
            await #expect(throws: RecoveryJournalError.invalidRecord) {
                try await Self.replay(fixture, gates: gates, store: store).replay(sealedCut: 0, resultDigests: digests)
            }
            #expect(try await InvitationCodeRepository.retirement(firstRequest.codeID, on: app.db) == nil)
            #expect(try await InvitationCodeRepository.retirement(secondRequest.codeID, on: app.db) == nil)
        }
    }
}
