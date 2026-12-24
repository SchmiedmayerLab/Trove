//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import Testing
import TroveAPIClient
@testable import TroveSensorKit


struct SensorKitSliceJournalTests {
    @Test
    func sliceCoverageAndQueuedIntentsSurviveRestartUnchanged() async throws {
        let fixture = SensorKitRecordingFixture()
        let snapshot = try fixture.snapshot(studyWindows: [(-3600, nil), (0.5, 1)])
        try await fixture.journal.withJournal(sourceToken: fixture.entry.sourceToken, collectionSnapshot: snapshot) { journal, url in
            var batch = try fixture.batch()
            batch.slicePreparation = try fixture.slicePreparation(snapshot: snapshot, state: await journal.collectionState())
            batch.usesRecordingSlices = true
            let slices = try #require(batch.slicePreparation?.slices)
            let acquisition = try SensorKitAcquisition(journal: journal, scope: fixture.journal.scope, validateSession: {})
            _ = try await acquisition.stage(batch, localID: fixture.journal.localID, queryID: fixture.journal.localID)
            let queued = try await journal.pendingDeliveryIDs()
            var attempts: [UUID: Data] = [:]
            for eventID in queued { attempts[eventID] = try await journal.prepareAttempt(eventID)?.bytes }
            await journal.close()

            let reopened = try EventDeliveryJournal(url: url, scope: fixture.journal.scope, mode: .openExisting)
            #expect(try await Self.slices(of: batch, fixture: fixture, in: reopened) == slices)
            let retry = try SensorKitAcquisition(journal: reopened, scope: fixture.journal.scope, validateSession: {})
            let page = try await retry.stage(batch, localID: fixture.journal.localID, queryID: fixture.journal.localID)
            #expect(page.recoveredStagedBatch && page.eventIDs.isEmpty)
            #expect(try await reopened.pendingDeliveryIDs() == queued)
            for eventID in queued {
                #expect(try await reopened.prepareAttempt(eventID)?.bytes == attempts[eventID])
            }
            #expect(try await Self.slices(of: batch, fixture: fixture, in: reopened) == slices)
            await reopened.close()
        }
    }

    @Test(arguments: ["files", "bytes"])
    func sliceBudgetRefusalRetainsNoSliceAndDoesNotAcknowledge(budget: String) async throws {
        let fixture = SensorKitRecordingFixture()
        let snapshot = try fixture.snapshot(studyWindows: [(-3600, nil), (0.5, 1)])
        // Three slices are planned; the journal admits two files or fewer bytes than their compressed recordings.
        let limits: EventDeliveryJournal.Limits = budget == "files" ? .init(maximumRecordingFiles: 2) : .init(maximumPendingRecordingBytes: 64)
        try await fixture.journal.withJournal(
            limits: limits, sourceToken: fixture.entry.sourceToken, collectionSnapshot: snapshot
        ) { journal, _ in
            var batch = try fixture.batch { Issue.record("A refused slice batch acknowledged native data") }
            batch.slicePreparation = try fixture.slicePreparation(snapshot: snapshot, state: await journal.collectionState())
            batch.usesRecordingSlices = true
            #expect(batch.slicePreparation?.slices.count == 3)
            let acquisition = try SensorKitAcquisition(journal: journal, scope: fixture.journal.scope, validateSession: {})
            await #expect(throws: EventDeliveryJournal.JournalError.capacityExceeded) {
                try await acquisition.stage(batch, localID: fixture.journal.localID, queryID: fixture.journal.localID)
            }
            #expect(try await journal.pendingDeliveryIDs().isEmpty)
            #expect(try await Self.slices(of: batch, fixture: fixture, in: journal).isEmpty)
            let cursor = try #require(await journal.checkpoint(for: fixture.journal.sourceID).cursor)
            #expect(try SensorKitBatchReceipt(encoded: cursor).phase == .prepared)
        }
    }
}


extension SensorKitSliceJournalTests {
    /// Without the replay, the rows before the adoption would be lost together with the ones after it.
    @Test
    func anUnsentSliceIsCutAgainAtTheEndOfItsConsent() async throws {
        let fixture = SensorKitRecordingFixture()
        let snapshot = try fixture.snapshot(studyWindows: [(-3600, nil)])
        try await fixture.journal.withJournal(sourceToken: fixture.entry.sourceToken, collectionSnapshot: snapshot) { journal, _ in
            var batch = try fixture.batch()
            batch.slicePreparation = try fixture.slicePreparation(snapshot: snapshot, state: await journal.collectionState())
            batch.usesRecordingSlices = true
            let acquisition = try SensorKitAcquisition(journal: journal, scope: fixture.journal.scope, validateSession: {})
            _ = try await acquisition.stage(batch, localID: fixture.journal.localID, queryID: fixture.journal.localID)
            let queued = try await journal.pendingDeliveryIDs()
            #expect(try await Self.slices(of: batch, fixture: fixture, in: journal).map(\.rows) == [0..<128])

            let state = try await Self.endConsent(at: fixture.rowInstant.addingTimeInterval(0.5), in: journal, fixture: fixture)
            #expect(try await journal.pendingDeliveryIDs().isEmpty)
            #expect(try await Self.slices(of: batch, fixture: fixture, in: journal).isEmpty)
            let ended = try #require(state.snapshot)
            #expect(try await Self.isUnread(batch, by: ended, in: journal, fixture: fixture))

            batch.slicePreparation = try fixture.slicePreparation(snapshot: ended, state: state)
            let queryID = UUID()
            let definition = try SensorKitQueryDefinition(
                sourceToken: batch.sourceToken, deviceProductType: batch.deviceProductType, replayAuthority: String(repeating: "a", count: 64)
            )
            _ = try await journal.createQuery(for: fixture.journal.sourceID, queryID: queryID, definition: definition.encoded())
            _ = try await acquisition.stage(batch, localID: fixture.journal.localID, queryID: queryID)
            let recut = try await journal.pendingDeliveryIDs()
            #expect(recut.count == 1 && recut != queued)
            #expect(try await Self.slices(of: batch, fixture: fixture, in: journal).map(\.rows) == [0..<50])
            #expect(try await !Self.isUnread(batch, by: ended, in: journal, fixture: fixture))
        }
    }

    /// The results can come back in another order than the slices. Only the slice of the removed delivery is freed.
    @Test
    func aSliceIsLinkedToTheDeliveryOfItsRecord() async throws {
        let fixture = SensorKitRecordingFixture()
        let snapshot = try fixture.snapshot(studyWindows: [(-3600, nil), (0.5, 1)])
        try await fixture.journal.withJournal(sourceToken: fixture.entry.sourceToken, collectionSnapshot: snapshot) { journal, _ in
            let state = try await journal.collectionState()
            var batch = try fixture.batch()
            let preparation = try fixture.slicePreparation(snapshot: snapshot, state: state)
            batch.slicePreparation = preparation
            batch.usesRecordingSlices = true
            #expect(preparation.slices.map(\.rows) == [0..<50, 50..<100, 100..<128])
            var receipt = try SensorKitBatchReceipt(batch: batch)
            let evidence = try fixture.evidence(batch, endOffset: 2)
            var checkpoint = try await journal.collectionCheckpoint(for: fixture.journal.sourceID, state: state, queryID: fixture.journal.localID)
            try await journal.prepareSensorKitBatch(from: checkpoint, nextCursor: receipt.encoded(), evidence: evidence)
            checkpoint = try await journal.collectionCheckpoint(for: fixture.journal.sourceID, state: state, queryID: fixture.journal.localID)
            let source = try #require(await journal.sourceSetup(for: fixture.journal.localID).binding?.source)
            let exporter = try await SensorKitAcquisition.exporter(
                source: source, privacy: journal.identityScope(for: fixture.journal.sourceID), facts: batch.facts
            )
            let prepared = try await SensorKitAcquisition.payloads(
                preparation.inputs, exporter: exporter, facts: batch.facts, snapshot: snapshot, limits: journal.configuredLimits
            )
            receipt.phase = .staged
            _ = try await journal.stageSensorKitBatch(
                from: checkpoint,
                nextCursor: receipt.encoded(),
                payloads: prepared.payloads.reversed(),
                evidence: evidence,
                consents: snapshot.acceptedConsents,
                recordingDeclarations: prepared.declarations.reversed(),
                sourceRecordIDs: prepared.sourceRecordIDs.reversed(),
                recordingSlices: preparation.slices
            )

            // Only the last slice has rows after this end.
            _ = try await Self.endConsent(at: fixture.rowInstant.addingTimeInterval(1), in: journal, fixture: fixture)
            #expect(try await journal.pendingDeliveryIDs().count == 2)
            #expect(try await Self.slices(of: batch, fixture: fixture, in: journal).map(\.rows) == [0..<50, 50..<100])
        }
    }

    /// The other study still receives the queued slice, so its rows are not cut a second time.
    @Test
    func aSliceForAnotherStudyStaysRetained() async throws {
        let fixture = SensorKitRecordingFixture()
        let snapshot = try fixture.snapshot(studyWindows: [(-3600, nil), (-3600, nil)])
        try await fixture.journal.withJournal(sourceToken: fixture.entry.sourceToken, collectionSnapshot: snapshot) { journal, _ in
            var batch = try fixture.batch()
            batch.slicePreparation = try fixture.slicePreparation(snapshot: snapshot, state: await journal.collectionState())
            batch.usesRecordingSlices = true
            let acquisition = try SensorKitAcquisition(journal: journal, scope: fixture.journal.scope, validateSession: {})
            _ = try await acquisition.stage(batch, localID: fixture.journal.localID, queryID: fixture.journal.localID)
            let queued = try await journal.pendingDeliveryIDs()

            _ = try await Self.endConsent(at: fixture.rowInstant.addingTimeInterval(0.5), in: journal, fixture: fixture)
            #expect(try await journal.pendingDeliveryIDs() == queued)
            #expect(try await Self.slices(of: batch, fixture: fixture, in: journal).map(\.rows) == [0..<128])
        }
    }
}


extension SensorKitSliceJournalTests {
    /// Retains the plan of the first study with a new consent from `end` that requests nothing.
    private static func endConsent(
        at end: Date, in journal: EventDeliveryJournal, fixture: SensorKitRecordingFixture
    ) async throws -> ParticipantCollectionState {
        let state = try await journal.collectionState()
        var plans = state.collections.map(\.plan)
        // The snapshot orders its plans by enrollment identifier, and the fixture's identifiers are random.
        let first = try #require(plans.firstIndex { UUID(uuidString: $0.enrollmentId) == fixture.journal.enrollmentID })
        plans[first].windows[0].end = end
        for index in plans[first].windows[0].requirements.indices { plans[first].windows[0].requirements[index].end = end }
        plans[first].windows.append(
            .init(consentId: UUID().uuidString, publicationId: UUID().uuidString, revision: 2, start: end, requirements: [])
        )
        plans[first].stateVersion += 1
        plans[first].asOf = .now
        let snapshot = try ParticipantCollectionSnapshot(plans: plans, enrollmentIDs: plans.compactMap { UUID(uuidString: $0.enrollmentId) })
        return try await journal.retainCollectionSnapshot(snapshot, replacing: state)
    }

    private static func isUnread(
        _ batch: SensorKitAcquisition.Batch,
        by snapshot: ParticipantCollectionSnapshot,
        in journal: EventDeliveryJournal,
        fixture: SensorKitRecordingFixture
    ) async throws -> Bool {
        let row = try #require(await journal.sensorKitBatchEvidencePage(
            sourceID: fixture.journal.sourceID, sourceTypeIdentifier: batch.sourceToken
        ).first)
        return try snapshot.hasUnstagedStudy(
            for: #require(batch.inputs.first).profile,
            sourceTypeIdentifier: batch.sourceToken,
            effectiveStart: row.evidence.effectiveStart,
            effectiveEnd: row.evidence.effectiveEnd,
            staged: row.stagedConsents
        )
    }

    private static func slices(
        of batch: SensorKitAcquisition.Batch, fixture: SensorKitRecordingFixture, in journal: EventDeliveryJournal
    ) async throws -> [SensorKitRecordingSlice] {
        try await journal.sensorKitRecordingSlices(
            sourceID: fixture.journal.sourceID,
            sourceTypeIdentifier: batch.sourceToken,
            deviceProductType: batch.deviceProductType,
            coordinate: batch.coordinate
        )
    }
}
