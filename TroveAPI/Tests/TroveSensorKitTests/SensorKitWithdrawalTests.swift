//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import GroveSensorKitFHIR
import Testing
@testable import TroveAPIClient
@testable import TroveSensorKit


struct SensorKitWithdrawalTests {
    /// Both studies request the summary and its recording. The first study's summary window ended before the record, so
    /// its target covers only the recording, which the exchange format does not admit alone.
    private static func snapshot(_ fixture: SensorKitRecordingFixture) throws -> ParticipantCollectionSnapshot {
        var plans = try fixture.snapshot(studyWindows: [(-3600, nil), (-3600, nil)]).plans
        // The snapshot orders its plans by enrollment identifier, and the fixture's identifiers are random.
        let first = try #require(plans.firstIndex { $0.enrollmentId == fixture.journal.enrollmentID.uuidString.lowercased() })
        plans[first].windows[0].requirements[0].end = fixture.rowInstant.addingTimeInterval(-60)
        return try ParticipantCollectionSnapshot(plans: plans, enrollmentIDs: [fixture.journal.enrollmentID, fixture.recordingEnrollmentID])
    }

    /// The process stops after it queued one record for both studies. The restarted app uploads the same targets and file.
    @Test
    func recordOfTwoStudiesKeepsItsTargetsAndFileOverARestart() async throws {
        let fixture = SensorKitRecordingFixture()
        let snapshot = try fixture.snapshot(studyWindows: [(-3600, nil), (-3600, nil)])
        try await fixture.journal.withJournal(sourceToken: fixture.entry.sourceToken, collectionSnapshot: snapshot) { journal, url in
            let acquisition = try SensorKitAcquisition(journal: journal, scope: fixture.journal.scope, validateSession: {})
            _ = try await acquisition.stage(fixture.batch(), localID: fixture.journal.localID, queryID: fixture.journal.localID)
            let ids = try await journal.pendingDeliveryIDs()
            #expect(ids.count == 1)
            let id = try #require(ids.first)
            let staged = try await journal.loadAttempt(id)
            let recording = try #require(await journal.recordingReferences(for: id).first)
            let transfer = try #require(await journal.recordingTransfer(for: recording.id)).commitment
            await journal.close()

            let reopened = try EventDeliveryJournal(url: url, scope: fixture.journal.scope, mode: .openExisting)
            let upload = try #require(await reopened.prepareAttempt(id))
            let targets = upload.commitment.targetIntent.targets
            #expect(Set(targets.map(\.consentID)) == [fixture.journal.consentID, fixture.recordingConsentID])
            let isComplete = targets.allSatisfy { $0.outputFullURLs.count == 2 }
            #expect(isComplete)
            #expect(upload.bytes == staged.bytes && upload.commitment.targetIntent.sha256 == staged.commitment.targetIntent.sha256)
            let restored = try #require(await reopened.recordingTransfer(for: recording.id)).commitment
            let consents = Set(restored.declaration.targets.map(\.consentId))
            let expected = Set(targets.map { $0.consentID.uuidString.lowercased() })
            #expect(restored.serialized == transfer.serialized && consents == expected)
            let file = try await reopened.recordingURL(for: recording.id)
            #expect(FileManager.default.fileExists(atPath: file.path))
            await reopened.close()
        }
    }

    @Test(arguments: [true, false])
    func recordThatTheRemainingStudyCannotReceiveCompletelyIsRemovedWithItsFile(partialStudyRemains: Bool) async throws {
        let fixture = SensorKitRecordingFixture()
        let snapshot = try Self.snapshot(fixture)
        try await fixture.journal.withJournal(sourceToken: fixture.entry.sourceToken, collectionSnapshot: snapshot) { journal, _ in
            let source = try #require(await journal.sourceSetup(for: fixture.journal.localID).binding?.source)
            let facts = try fixture.journal.batch().facts
            let prepared = try await SensorKitAcquisition.payloads(
                [fixture.input(rows: 0..<128, sourceRecordID: UUID())],
                exporter: SensorKitAcquisition.exporter(
                    source: source, privacy: journal.identityScope(for: fixture.journal.sourceID), facts: facts
                ),
                facts: facts,
                snapshot: snapshot,
                limits: journal.configuredLimits
            )
            let ids = try await journal.stage(
                from: journal.checkpoint(for: fixture.journal.sourceID),
                nextCursor: Data([1]),
                payloads: prepared.payloads,
                recordingDeclarations: prepared.declarations
            )
            let id = try #require(ids.first)
            let original = try await journal.loadAttempt(id)
            let coverage = Dictionary(uniqueKeysWithValues: original.commitment.targetIntent.targets.map { ($0.consentID, $0.outputFullURLs.count) })
            #expect(coverage == [fixture.journal.consentID: 1, fixture.recordingConsentID: 2])
            let file = try await journal.recordingURL(for: #require(original.recordings.first).id)

            let withdrawn = partialStudyRemains ? fixture.recordingEnrollmentID : fixture.journal.enrollmentID
            try await journal.confirmWithdrawals(of: [withdrawn], state: journal.collectionState())
            if partialStudyRemains {
                #expect(try await journal.pendingDeliveryIDs().isEmpty)
                #expect(!FileManager.default.fileExists(atPath: file.path))
            } else {
                #expect(try await journal.pendingDeliveryIDs() == [id])
                #expect(try await journal.loadAttempt(id).commitment.targetIntent.targets.map(\.consentID) == [fixture.recordingConsentID])
                #expect(FileManager.default.fileExists(atPath: file.path))
            }
        }
    }
}
