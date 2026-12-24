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


struct EnrollmentEndCollectionTests {
    private typealias Fixture = HeartRatePlannerFixture

    @Test
    func anEndedEnrollmentIsReadButNotRecorded() throws {
        let ended = Self.plan(ending: Fixture.date(200))
        let other = Fixture.plan(start: -600, end: 50)
        let snapshot = try ParticipantCollectionSnapshot(
            plans: [ended, other], enrollmentIDs: [ended, other].compactMap { UUID(uuidString: $0.enrollmentId) }
        )
        let consents = Set([ended, other].compactMap { UUID(uuidString: $0.windows[0].consentId) })
        #expect(try Set(snapshot.consentIDs(forHeartRateAt: Fixture.date(0))) == consents)
        #expect(try snapshot.consentIDs(forHeartRateAt: Fixture.date(200)).isEmpty)
        #expect(try Set(snapshot.ongoing(at: Fixture.date(199)).consentIDs(forHeartRateAt: Fixture.date(0))) == consents)
        let ongoing = try snapshot.ongoing(at: Fixture.date(200))
        #expect(try ongoing.consentIDs(forHeartRateAt: Fixture.date(0)) == [#require(UUID(uuidString: other.windows[0].consentId))])
        // The end of a measurement window alone does not end an enrollment.
        #expect(try snapshot.ongoing(at: Fixture.date(200_000)).permitsHeartRateAcquisition)
    }

    @Test
    func aStreamDroppedByANewRevisionIsReadButNotRequested() throws {
        let plan = Fixture.adopt(Fixture.plan(), at: 200, start: nil)
        let snapshot = try ParticipantCollectionSnapshot(plans: [plan], enrollmentIDs: [#require(UUID(uuidString: plan.enrollmentId))])
        #expect(snapshot.acquisitionStreams == [.heartRate])
        #expect(try snapshot.ongoing(at: Fixture.date(200)).acquisitionStreams.isEmpty)
        #expect(snapshot.measurementEnd(of: .heartRate) == Fixture.date(200))
    }

    @Test
    func anEndedEnrollmentStaysReadableUntilItIsStopped() async throws {
        try await DeliveryFixture.withJournal(query: Fixture.definition()) { journal, url in
            let end = Date(timeIntervalSince1970: 1_700_000_000)
            var plan = Self.plan(ending: end)
            plan.asOf = end.addingTimeInterval(-1)
            plan.windows[0].start = end.addingTimeInterval(-100)
            plan.windows[0].requirements[0].start = end.addingTimeInterval(-1000)
            plan.windows[0].consentId = DeliveryFixture.consentID.uuidString.lowercased()
            _ = try await Fixture.retain([plan], in: journal)
            let queued = try await DeliveryFixture.stage(journal, changes: ["before the end"])
            let id = try #require(queued.first)
            let bytes = try await journal.loadAttempt(id).bytes
            await journal.close()
            let reopened = try EventDeliveryJournal(url: url, scope: DeliveryFixture.scope, mode: .openExisting)
            let state = try await reopened.collectionState()
            let checkpoint = try await reopened.collectionCheckpoint(for: DeliveryFixture.sourceID, state: state)
            _ = try await reopened.stage(from: checkpoint, nextCursor: Data([9]), payloads: [])
            let advanced = try await reopened.collectionCheckpoint(for: DeliveryFixture.sourceID, state: state)
            #expect(advanced.cursor == Data([9]))
            #expect(try await reopened.pendingDeliveryIDs() == queued)
            // The app learns of a closure or withdrawal at its next refresh and stops the enrollment.
            let stopped = try await reopened.stopCollection(for: #require(UUID(uuidString: plan.enrollmentId)))
            await #expect(throws: DeliveryJournalError.staleCheckpoint) {
                try await reopened.stage(from: advanced, nextCursor: Data([10]), payloads: [])
            }
            await #expect(throws: ParticipantCollectionSnapshot.CollectionError.collectionNotAuthorized) {
                try await reopened.collectionCheckpoint(for: DeliveryFixture.sourceID, state: stopped)
            }
            // Only the withdrawal that the server confirmed removes a queued record.
            #expect(try await reopened.pendingDeliveryIDs() == queued)
            #expect(try await reopened.loadAttempt(id).bytes == bytes)
            await reopened.close()
        }
    }

    @Test
    func aLiveQueryReadsUntilTheLastAcceptedWindow() async throws {
        try await DeliveryFixture.withJournal(query: Fixture.definition()) { journal, _ in
            let ended = Self.plan(ending: Fixture.date(200))
            let state = try await Fixture.retain([ended], in: journal)
            let checkpoint = try await journal.checkpoint(for: DeliveryFixture.sourceID)
            let stored = try HealthKitQueryDefinition(bytes: checkpoint.queryDefinition)
            let read = try #require(state.snapshot).readDefinition(for: checkpoint)
            #expect(stored.end == nil && read.end == Fixture.date(200))
            #expect(read.start == stored.start && read.kind == .live && read.stream == stored.stream)
            let joined = try await Fixture.retain([ended, Fixture.plan()], in: journal)
            let current = try await journal.checkpoint(for: DeliveryFixture.sourceID)
            #expect(try #require(joined.snapshot).readDefinition(for: current) == stored)
        }
    }

    /// What was read for the ended enrollment is not known to the later one, and the anchor of the live query passed the
    /// time between them without those samples. So the later study reads its whole window again.
    @Test
    func aLaterEnrollmentReadsItsWholeWindowAgain() async throws {
        try await DeliveryFixture.withJournal(query: Fixture.definition()) { journal, _ in
            let ended = Self.plan(ending: Fixture.date(200))
            let first = try await Fixture.retain([ended], in: journal)
            let before = try await journal.healthKitQueryPlan(for: DeliveryFixture.sourceID, state: first, at: Fixture.liveStart)
            for query in before.queries {
                _ = try await journal.stage(from: query.checkpoint, nextCursor: Data([9]), payloads: [], queryExhausted: true)
            }
            let joined = try await Fixture.retain([ended, Fixture.plan(start: 100)], in: journal)
            let after = try await journal.healthKitQueryPlan(for: DeliveryFixture.sourceID, state: joined, at: Fixture.date(500))
            let known = Set(before.queries.map(\.checkpoint.queryID))
            let added = after.queries.filter { !known.contains($0.checkpoint.queryID) }.map(\.definition)
            #expect(added == [try HealthKitQueryDefinition(profile: .heartRate, kind: .historical, start: Fixture.date(100), end: Fixture.date(500))])
        }
    }

    /// HealthKit answers a type the app never asked for with no samples. That is no finished query.
    @Test
    func aStreamWithoutRequestedAccessStaysPendingAndDoesNotHoldTheSweepOpen() async throws {
        try await DeliveryFixture.withJournal(query: Fixture.definition()) { journal, _ in
            var weight = Self.plan(ending: Fixture.date(200))
            weight.windows[0].requirements[0].profile = CollectionObservationProfile.bodyWeight.rawValue
            weight.windows[0].requirements[0].sourceTypeIdentifier = try #require(CollectionObservationProfile.bodyWeight.nativeSourceTypeIdentifier)
            let state = try await Fixture.retain([Self.plan(ending: Fixture.date(200)), weight], in: journal)
            let plan = try await journal.healthKitQueryPlan(for: DeliveryFixture.sourceID, state: state, at: Fixture.date(300))
            for query in plan.queries where query.definition.stream == .heartRate {
                _ = try await journal.stage(from: query.checkpoint, nextCursor: Data([9]), payloads: [], queryExhausted: true)
            }
            #expect(try await journal.finishHealthKitQuerySweep(plan, state: state) == false)
            #expect(try await journal.finishHealthKitQuerySweep(plan, state: state, streams: [.heartRate]))
            let next = try await journal.healthKitQueryPlan(for: DeliveryFixture.sourceID, state: state, at: Fixture.date(300))
            let skipped = next.pendingQueries.filter { $0.definition.stream == .bodyWeight }
            #expect(!skipped.isEmpty && skipped.allSatisfy { $0.checkpoint.cursor == nil && !$0.checkpoint.queryExhausted })
        }
    }

    @Test
    func aRefreshCannotRenewTheEnrollmentEnd() async throws {
        try await DeliveryFixture.withJournal { journal, _ in
            let plan = Self.plan(ending: Fixture.date(200))
            let retained = try await Fixture.retain([plan], in: journal)
            var renewed = plan
            renewed.endsAt = Fixture.date(300)
            renewed.windows[0].end = renewed.endsAt
            renewed.windows[0].requirements[0].end = renewed.endsAt
            renewed.stateVersion += 1
            await #expect(throws: DeliveryJournalError.staleCollectionState) { try await Fixture.retain([renewed], in: journal) }
            #expect(try await journal.collectionState().revision == retained.revision)
        }
    }
}


extension EnrollmentEndCollectionTests {
    private static func plan(ending end: Date) -> Components.Schemas.ParticipantCollectionPlan {
        var plan = Fixture.plan()
        plan.endsAt = end
        plan.windows[0].end = end
        plan.windows[0].requirements[0].end = end
        return plan
    }
}
