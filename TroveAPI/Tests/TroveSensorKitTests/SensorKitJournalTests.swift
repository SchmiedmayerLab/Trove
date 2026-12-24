//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import Testing
@testable import TroveAPIClient
@testable import TroveSensorKit


struct SensorKitJournalTests {
    @Test
    func crashAfterStagingReplaysOnlyAcknowledgement() async throws {
        let fixture = SensorKitJournalFixture()
        try await fixture.withJournal { journal, url in
            let acquisition = try SensorKitAcquisition(journal: journal, scope: fixture.scope, validateSession: {})
            let batch = try fixture.batch {
                #expect(try await journal.pendingDeliveryIDs().count == 1)
                throw SensorKitJournalFixture.Failure.interrupted
            }
            await #expect(throws: SensorKitJournalFixture.Failure.self) {
                try await acquisition.stage(batch, localID: fixture.localID, queryID: fixture.localID)
            }
            let eventID = try #require(await journal.pendingDeliveryIDs().first)
            let exact = try #require(await journal.prepareAttempt(eventID)).bytes
            let cursor = try #require(await journal.checkpoint(for: fixture.sourceID).cursor)
            #expect(try SensorKitBatchReceipt(encoded: cursor).phase == .staged)
            await journal.close()
            let restored = try EventDeliveryJournal(url: url, scope: fixture.scope, mode: .openExisting)
            let retry = try SensorKitAcquisition(journal: restored, scope: fixture.scope, validateSession: {})
            let page = try await retry.stage(fixture.batch(), localID: fixture.localID, queryID: fixture.localID)
            #expect(page.recoveredStagedBatch)
            #expect(page.eventIDs.isEmpty)
            #expect(try await restored.pendingDeliveryIDs() == [eventID])
            #expect(try await restored.prepareAttempt(eventID)?.bytes == exact)
            await restored.close()
        }
    }

    /// SensorKit releases a sample 24 hours after its recording, which can be after the enrollment ended.
    @Test
    func dataReleasedAfterTheEnrollmentEndKeepsItsConsent() async throws {
        let day: TimeInterval = 24 * 60 * 60
        let fixture = SensorKitJournalFixture(instant: .now.addingTimeInterval(-day - 60))
        let snapshot = try fixture.snapshot(ending: fixture.instant.addingTimeInterval(30))
        #expect(try snapshot.ongoing().permitsSensorKitAcquisition == false)
        try await fixture.withJournal(collectionSnapshot: snapshot) { journal, _ in
            let acquisition = try SensorKitAcquisition(journal: journal, scope: fixture.scope, validateSession: {})
            let released = try await acquisition.stage(fixture.batch(), localID: fixture.localID, queryID: fixture.localID)
            let event = try #require(released.eventIDs.first)
            let targets = try await journal.loadAttempt(event).commitment.targetIntent.targets
            #expect(released.eventIDs.count == 1 && targets.map(\.consentID) == [fixture.consentID])

            let later = try fixture.batch(coordinate: "durable-batch-two", offset: 60)
            let recordedAfterTheEnd = try await acquisition.stage(later, localID: fixture.localID, queryID: fixture.localID)
            #expect(recordedAfterTheEnd.eventIDs.isEmpty)
            #expect(try await journal.pendingDeliveryIDs() == [event])
        }
    }

    @Test
    func capacityFailureRetainsPreparationWithoutAcknowledgement() async throws {
        let fixture = SensorKitJournalFixture()
        try await fixture.withJournal(limits: .init(maximumPayloadBytes: 1)) { journal, _ in
            let acquisition = try SensorKitAcquisition(journal: journal, scope: fixture.scope, validateSession: {})
            let batch = try fixture.batch { Issue.record("Capacity failure acknowledged native cursor") }
            await #expect(throws: EventDeliveryJournal.JournalError.recordTooLarge) {
                try await acquisition.stage(batch, localID: fixture.localID, queryID: fixture.localID)
            }
            #expect(try await journal.pendingDeliveryIDs().isEmpty)
            let cursor = try #require(await journal.checkpoint(for: fixture.sourceID).cursor)
            #expect(try SensorKitBatchReceipt(encoded: cursor).phase == .prepared)
        }
    }

    @Test
    func conversionRefusalNeverAdvancesNativeCursor() async throws {
        let fixture = SensorKitJournalFixture()
        try await fixture.withJournal { journal, _ in
            let acquisition = try SensorKitAcquisition(journal: journal, scope: fixture.scope, validateSession: {})
            let batch = try fixture.batch(valid: false) { Issue.record("Refused batch acknowledged native cursor") }
            await #expect(throws: SensorKitAcquisition.AcquisitionError.conversionRefused) {
                try await acquisition.stage(batch, localID: fixture.localID, queryID: fixture.localID)
            }
            #expect(try await journal.pendingDeliveryIDs().isEmpty)
            let cursor = try #require(await journal.checkpoint(for: fixture.sourceID).cursor)
            #expect(try SensorKitBatchReceipt(encoded: cursor).phase == .prepared)
        }
    }

    @Test
    func accountChangeAfterPreparationCannotStageOrAcknowledge() async throws {
        let fixture = SensorKitJournalFixture()
        try await fixture.withJournal { journal, _ in
            let acquisition = try SensorKitAcquisition(journal: journal, scope: fixture.scope) {
                if try await journal.checkpoint(for: fixture.sourceID).cursor != nil {
                    throw SensorKitJournalFixture.Failure.interrupted
                }
            }
            let batch = try fixture.batch { Issue.record("Previous account acknowledged native cursor") }
            await #expect(throws: SensorKitAcquisition.AcquisitionError.authenticationRequired) {
                try await acquisition.stage(batch, localID: fixture.localID, queryID: fixture.localID)
            }
            #expect(try await journal.pendingDeliveryIDs().isEmpty)
            let cursor = try #require(await journal.checkpoint(for: fixture.sourceID).cursor)
            #expect(try SensorKitBatchReceipt(encoded: cursor).phase == .prepared)
        }
    }

    @Test
    func localWithdrawalRejectsStagedReplayWithoutDeletingQueuedBytes() async throws {
        let fixture = SensorKitJournalFixture()
        try await fixture.withJournal { journal, _ in
            let acquisition = try SensorKitAcquisition(journal: journal, scope: fixture.scope, validateSession: {})
            await #expect(throws: SensorKitJournalFixture.Failure.self) {
                try await acquisition.stage(
                    fixture.batch { throw SensorKitJournalFixture.Failure.interrupted },
                    localID: fixture.localID,
                    queryID: fixture.localID
                )
            }
            let before = try await journal.pendingDeliveryIDs()
            try await journal.stopCollection(for: fixture.enrollmentID)
            let batch = try fixture.batch { Issue.record("Withdrawal acknowledged native cursor") }
            await #expect(throws: ParticipantCollectionSnapshot.CollectionError.collectionNotAuthorized) {
                try await acquisition.stage(batch, localID: fixture.localID, queryID: fixture.localID)
            }
            #expect(try await journal.pendingDeliveryIDs() == before)
        }
    }
}
