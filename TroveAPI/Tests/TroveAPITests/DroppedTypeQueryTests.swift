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


/// A type that a later revision no longer requests is read for the time before that revision was accepted, and never after it.
struct DroppedTypeQueryTests {
    private typealias Fixture = HeartRatePlannerFixture

    /// The live query of the fixture starts at 100. The later consent is adopted at 200.
    @Test
    func aLiveQueryOfADroppedTypeEndsAtTheAdoption() async throws {
        try await DeliveryFixture.withJournal(query: Fixture.definition()) { journal, _ in
            let state = try await Fixture.retain([Fixture.adopt(Fixture.plan(), at: 200, start: nil)], in: journal)
            let checkpoint = try await journal.checkpoint(for: DeliveryFixture.sourceID)
            let read = try #require(state.snapshot).readDefinition(for: checkpoint)
            #expect(read.kind == .live && read.end == Fixture.date(200))
        }
    }

    @Test
    func aRequirementThatNeverStartedDoesNotExtendTheRead() async throws {
        try await DeliveryFixture.withJournal(query: Fixture.definition()) { journal, _ in
            var plan = Fixture.adopt(Fixture.plan(), at: 200, start: 300)
            plan = Fixture.adopt(plan, at: 250, start: nil)
            plan.windows[1].requirements[0].end = Fixture.date(300)
            let state = try await Fixture.retain([plan], in: journal)
            let checkpoint = try await journal.checkpoint(for: DeliveryFixture.sourceID)
            let read = try #require(state.snapshot).readDefinition(for: checkpoint)
            #expect(read.end == Fixture.date(200))
        }
    }

    @Test
    func aSourceSetUpAfterTheDropCreatesNoLiveQueryForTheType() async throws {
        try await DeliveryFixture.withJournal(query: Fixture.definition()) { journal, _ in
            var dropped = Fixture.plan()
            dropped.windows[0].requirements[0].profile = CollectionObservationProfile.bodyWeight.rawValue
            dropped.windows[0].requirements[0].sourceTypeIdentifier = try #require(CollectionObservationProfile.bodyWeight.nativeSourceTypeIdentifier)
            let state = try await Fixture.retain([Fixture.plan(), Fixture.adopt(dropped, at: 200, start: nil)], in: journal)
            let first = try await journal.healthKitQueryPlan(for: DeliveryFixture.sourceID, state: state, at: Fixture.date(300))
            let weight = first.queries.filter { $0.definition.stream == .bodyWeight }.map(\.definition)
            #expect(weight == [
                try HealthKitQueryDefinition(profile: .bodyWeight, kind: .historical, start: Fixture.date(-600), end: Fixture.date(200))
            ])
            for query in first.queries {
                _ = try await journal.stage(from: query.checkpoint, nextCursor: Data([9]), payloads: [], queryExhausted: true)
            }
            // The missing live query must not start the sweep again in every pass.
            let second = try await journal.healthKitQueryPlan(for: DeliveryFixture.sourceID, state: state, at: Fixture.date(400))
            #expect(second.queries.count == first.queries.count && second.pendingQueries.isEmpty)
            let finished = try await journal.finishHealthKitQuerySweep(second, state: state)
            #expect(finished)
        }
    }

    @Test
    func aLiveQueryThatStartsAfterTheLastWindowIsNotRead() async throws {
        try await DeliveryFixture.withJournal(query: Fixture.definition()) { journal, _ in
            let state = try await Fixture.retain([Fixture.adopt(Fixture.plan(), at: 50, start: nil)], in: journal)
            let snapshot = try #require(state.snapshot)
            let checkpoint = try await journal.checkpoint(for: DeliveryFixture.sourceID)
            #expect(throws: ParticipantCollectionSnapshot.CollectionError.collectionNotAuthorized) {
                try snapshot.readDefinition(for: checkpoint)
            }
        }
    }
}
