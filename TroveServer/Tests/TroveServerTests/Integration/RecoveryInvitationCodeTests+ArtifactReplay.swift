// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit
import Testing
@testable import TroveServer
import Vapor


extension RecoveryInvitationCodeTests {
    enum ArtifactOwnerDefect: CaseIterable, Equatable, Sendable {
        case none
        case participant
        case study
        case enrollment
    }

    private static func omittedArtifact(
        _ admission: RecoveryInvitationCode, sibling: UUID, defect: ArtifactOwnerDefect
    ) throws -> RecoveryArtifactDiscard {
        let redemption = try #require(admission.redemption)
        let id = UUID()
        let study = defect == .study ? sibling : admission.studyID
        return .init(
            artifactID: id,
            ownerID: defect == .enrollment ? UUID() : redemption.enrollmentID,
            purpose: .consent,
            scope: .studyArtifact(team: admission.teamID, study: study, artifact: id),
            enrollmentParticipantID: defect == .participant ? UUID() : redemption.participantID,
            declarationID: nil
        )
    }

    private static func appendArtifact(
        _ artifact: RecoveryArtifactDiscard,
        at timestamp: Int64,
        gates: RecoveryGateRepository,
        store: any RecoveryJournalStore,
        sequence: UInt64 = 2
    ) async throws -> Data {
        let discarded = RecoveryArtifactDiscardEffect(
            predecessor: .ready, effectiveAtMicroseconds: timestamp, auditID: UUID()
        )
        return try await appendRestriction(
            .artifactDiscard(artifact),
            scopes: artifact.scopes,
            outcome: .artifactDiscarded(discarded),
            sequence: sequence,
            destination: (gates.writer, store)
        )
    }

    private static func assertOmittedArtifact(_ artifact: RecoveryArtifactDiscard, retired: Bool, on database: any Database) async throws {
        let sql = try #require(database as? any SQLDatabase)
        #expect(try await Enrollment.find(artifact.ownerID, on: database) == nil)
        #expect(try await StoredArtifact.find(artifact.artifactID, on: database) == nil)
        let receipts = try await sql.raw("""
            SELECT operation_id FROM public.recovery_operations WHERE retired_artifact_id = \(bind: artifact.artifactID) AND sealed
            """)
            .all()
        #expect(receipts.count == (retired ? 1 : 0))
        let audits = try await sql.raw("""
            SELECT id FROM public.audit_events WHERE target_id = \(bind: artifact.artifactID) AND action = 'artifact.discard.scheduled'
            """)
            .all()
        #expect(audits.count == (retired ? 1 : 0))
    }

    private static func assertConflictingArtifactAfterPrefix(
        _ admission: RecoveryInvitationCode,
        accepted: RecoveryInvitationCodeEffect,
        artifact: RecoveryArtifactDiscard,
        fixture: Fixture,
        gates: RecoveryGateRepository
    ) async throws {
        let store = JournalTestStore()
        let first = try await Self.append(admission, effect: accepted, sequence: 1, writer: gates.writer, store: store)
        let replay = Self.replay(fixture, gates: gates, store: store)
        try await replay.replay(sealedCut: 0, resultDigests: [first])
        let second = try await Self.appendArtifact(artifact, at: accepted.effectiveAtMicroseconds + 1, gates: gates, store: store)
        for _ in 0..<2 {
            await #expect(throws: RecoveryGateError.mismatch) {
                try await replay.replay(sealedCut: 1, resultDigests: [first, second])
            }
            try await Self.assertOmittedArtifact(artifact, retired: false, on: gates.database)
            let tombstone = try await InvitationCodeRepository.retirement(admission.codeID, on: gates.database)
            #expect(tombstone == .init(request: admission, effect: accepted))
        }
    }

    @Test(arguments: ArtifactOwnerDefect.allCases)
    func reverseOrderedOmittedArtifactUsesVerifiedRedemptionOwner(defect: ArtifactOwnerDefect) async throws {
        let fixture = Fixture()
        try await fixture.withApp { app, gates, accounts in
            let code = try await Self.code(study: fixture.scope.first, token: accounts.editor, app: app)
            let admission = try await Self.redemption(fixture: fixture, code: code, participant: accounts.participantID, enrollment: UUID(), app: app)
            let accepted = RecoveryInvitationCodeEffect(
                effectiveAtMicroseconds: admission.createdAtMicroseconds + 2, auditID: UUID(), endsAtMicroseconds: nil
            )
            let artifact = try Self.omittedArtifact(admission, sibling: fixture.scope.second, defect: defect)
            let store = JournalTestStore()
            let digests = [
                try await Self.appendArtifact(artifact, at: accepted.effectiveAtMicroseconds - 1, gates: gates, store: store, sequence: 1),
                try await Self.append(admission, effect: accepted, sequence: 2, writer: gates.writer, store: store)
            ]
            try await gates.transition(.fence)
            let replay = Self.replay(fixture, gates: gates, store: store)
            if defect == .none {
                for cut in [UInt64(0), 0, 2] {
                    try await replay.replay(sealedCut: cut, resultDigests: digests)
                    try await Self.assertOmittedArtifact(artifact, retired: true, on: app.db)
                    let tombstone = try await InvitationCodeRepository.retirement(admission.codeID, on: app.db)
                    #expect(tombstone == .init(request: admission, effect: accepted))
                }
            } else {
                for _ in 0..<2 {
                    await #expect(throws: RecoveryGateError.mismatch) {
                        try await replay.replay(sealedCut: 0, resultDigests: digests)
                    }
                    try await Self.assertOmittedArtifact(artifact, retired: false, on: app.db)
                    #expect(try await InvitationCodeRepository.retirement(admission.codeID, on: app.db) == nil)
                }
            }
        }
    }

    @Test(arguments: ArtifactOwnerDefect.allCases)
    func omittedArtifactUsesImmutableRedemptionOwner(defect: ArtifactOwnerDefect) async throws {
        let fixture = Fixture()
        try await fixture.withApp { app, gates, accounts in
            let code = try await Self.code(study: fixture.scope.first, token: accounts.editor, app: app)
            let admission = try await Self.redemption(fixture: fixture, code: code, participant: accounts.participantID, enrollment: UUID(), app: app)
            let accepted = RecoveryInvitationCodeEffect(
                effectiveAtMicroseconds: admission.createdAtMicroseconds + 1, auditID: UUID(), endsAtMicroseconds: nil
            )
            let artifact = try Self.omittedArtifact(admission, sibling: fixture.scope.second, defect: defect)
            let mixed = JournalTestStore()
            let digests = [
                try await Self.append(admission, effect: accepted, sequence: 1, writer: gates.writer, store: mixed),
                try await Self.appendArtifact(artifact, at: accepted.effectiveAtMicroseconds + 1, gates: gates, store: mixed)
            ]
            try await gates.transition(.fence)
            if defect == .none {
                let replay = Self.replay(fixture, gates: gates, store: mixed)
                for cut in [UInt64(0), 0, 2] {
                    try await replay.replay(sealedCut: cut, resultDigests: digests)
                    try await Self.assertOmittedArtifact(artifact, retired: true, on: app.db)
                    let tombstone = try await InvitationCodeRepository.retirement(admission.codeID, on: app.db)
                    #expect(tombstone == .init(request: admission, effect: accepted))
                }
            } else {
                await #expect(throws: RecoveryGateError.mismatch) {
                    try await Self.replay(fixture, gates: gates, store: mixed).replay(sealedCut: 0, resultDigests: digests)
                }
                #expect(try await InvitationCodeRepository.retirement(admission.codeID, on: app.db) == nil)
                try await Self.assertOmittedArtifact(artifact, retired: false, on: app.db)
                // The same conflict must be refused when the redemption tombstone belongs to the already sealed prefix.
                try await Self.assertConflictingArtifactAfterPrefix(admission, accepted: accepted, artifact: artifact, fixture: fixture, gates: gates)
            }
        }
    }
}
