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


struct HealthKitQueryCoverageTests {
    private typealias Fixture = HeartRatePlannerFixture

    @Test
    func adjacentAndOverlappingStudyWindowsProduceOneHistoricalQuery() async throws {
        try await DeliveryFixture.withJournal(query: Fixture.definition()) { journal, _ in
            let state = try await Fixture.retain([
                Fixture.plan(start: -90, end: -30), Fixture.plan(start: -60, end: 0), Fixture.plan(start: 0, end: 50)
            ], in: journal)
            let plan = try await journal.healthKitQueryPlan(for: DeliveryFixture.sourceID, state: state, at: Fixture.liveStart)
            #expect(Fixture.ranges(plan) == [Fixture.date(-90)..<Fixture.date(50)])
            #expect(plan.liveQueries.first == nil)
        }
    }

    @Test
    func laterStudyReadsItsWholeWindowBesideExistingPredicates() async throws {
        try await DeliveryFixture.withJournal(query: Fixture.definition()) { journal, _ in
            let first = Fixture.plan(start: -60, end: -30), second = Fixture.plan(start: 0, end: 50)
            let state = try await Fixture.retain([first, second], in: journal)
            _ = try await journal.healthKitQueryPlan(for: DeliveryFixture.sourceID, state: state, at: Fixture.liveStart)
            let next = try await Fixture.retain([first, second, Fixture.plan(start: -90)], in: journal)
            let plan = try await journal.healthKitQueryPlan(for: DeliveryFixture.sourceID, state: next, at: Fixture.liveStart)
            #expect(Fixture.ranges(plan) == [
                Fixture.date(-90)..<Fixture.liveStart, Fixture.date(-60)..<Fixture.date(-30), Fixture.origin..<Fixture.date(50)
            ])
        }
    }

    /// A study keeps the records of its earlier consents, so its new revision reads only the time before them.
    @Test
    func newRevisionReadsOnlyTheTimeItsStudyDoesNotHave() async throws {
        try await DeliveryFixture.withJournal(query: Fixture.definition()) { journal, _ in
            let study = Fixture.plan(start: 0), other = Fixture.plan(start: -900)
            let state = try await Fixture.retain([study, other], in: journal)
            let before = try await journal.healthKitQueryPlan(for: DeliveryFixture.sourceID, state: state, at: Fixture.liveStart)
            #expect(Fixture.ranges(before) == [Fixture.date(-900)..<Fixture.liveStart])
            let next = try await Fixture.retain([Fixture.adopt(study, at: 200, start: -600), other], in: journal)
            let after = try await journal.healthKitQueryPlan(for: DeliveryFixture.sourceID, state: next, at: Fixture.date(200))
            // The other study's reads do not count for this one.
            #expect(Fixture.ranges(after) == [Fixture.date(-900)..<Fixture.liveStart, Fixture.date(-600)..<Fixture.origin])
        }
    }

    @Test
    func futureOnlyRequirementDoesNotManufactureHistoricalWork() async throws {
        try await DeliveryFixture.withJournal(query: Fixture.definition()) { journal, _ in
            let state = try await Fixture.retain([Fixture.plan(start: 200)], in: journal)
            let plan = try await journal.healthKitQueryPlan(for: DeliveryFixture.sourceID, state: state, at: Fixture.liveStart)
            #expect(plan.queries.count == 1 && plan.liveQueries.first != nil)
            #expect(Fixture.ranges(plan).isEmpty)
        }
    }

    @Test
    func backwardsClockCannotLeaveAGapBeforeTheFixedLiveBoundary() async throws {
        try await DeliveryFixture.withJournal(query: Fixture.definition()) { journal, _ in
            let original = Fixture.plan(start: 200)
            let state = try await Fixture.retain([original], in: journal)
            _ = try await journal.healthKitQueryPlan(for: DeliveryFixture.sourceID, state: state, at: Fixture.liveStart)
            let adopted = Fixture.adopt(original, at: 300, start: -60)
            let next = try await Fixture.retain([adopted], in: journal)
            let plan = try await journal.healthKitQueryPlan(for: DeliveryFixture.sourceID, state: next, at: Fixture.date(50))
            #expect(Fixture.ranges(plan) == [Fixture.date(-60)..<Fixture.liveStart])
        }
    }
}
