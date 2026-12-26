//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//
#if canImport(HealthKit)

import Foundation
import GroveHealthKit
import HealthKit
import Testing
@testable import TroveAPIClient
@testable import TroveHealthKit


/// A watch writes a sleep stage after the night, so a stage that began during the enrollment can appear after its end.
struct EnrollmentEndSleepTests {
    private typealias Fixture = HeartRatePlannerFixture

    private static func stage(start: Double, end: Double) -> HKCategorySample {
        HKCategorySample(
            type: HKCategoryType(.sleepAnalysis),
            value: HKCategoryValueSleepAnalysis.asleepCore.rawValue,
            start: Fixture.date(start),
            end: Fixture.date(end)
        )
    }

    /// Answers like HealthKit, which returns no sample again to a query that starts at the anchor it returned.
    private static func read(_ samples: [HKCategorySample], in journal: EventDeliveryJournal, at now: Date) async throws {
        let latest = QueryAnchor(HKQueryAnchor(fromValue: 1 + samples.count))
        let acquisition = try HealthKitAcquisition(journal: journal, scope: DeliveryFixture.scope) {}
        let progress = try await acquisition.catchUp(
            localID: DeliveryFixture.epoch,
            application: .init(name: "Trove Test", bundleIdentifier: "org.trove.test", version: "1", build: "1"),
            host: .init(operatingSystemVersion: "27.2"),
            streams: [.sleepStage],
            at: now
        ) { definition, previous in
            .init(added: definition.kind == .live && previous != latest ? samples : [], deletedIDs: [], nextAnchor: latest)
        }
        #expect(progress == .caughtUp)
    }

    @Test
    func aStageWrittenAfterTheEndIsCollectedWhenItOverlapsTheEnrollment() async throws {
        let definition = try HealthKitQueryDefinition(profile: .sleepStage, kind: .live, start: Fixture.liveStart).encoded()
        try await DeliveryFixture.withJournal(query: definition) { journal, _ in
            let end = Fixture.date(200)
            var plan = Fixture.plan()
            plan.endsAt = end
            plan.windows[0].end = end
            plan.windows[0].requirements[0].end = end
            plan.windows[0].requirements[0].profile = CollectionObservationProfile.sleepStage.rawValue
            plan.windows[0].requirements[0].sourceTypeIdentifier = HKCategoryTypeIdentifier.sleepAnalysis.rawValue
            _ = try await Fixture.retain([plan], in: journal)

            try await Self.read([], in: journal, at: end)
            #expect(try await journal.pendingDeliveryIDs().isEmpty)

            let overlapping = Self.stage(start: 150, end: 260), following = Self.stage(start: 200, end: 260)
            try await Self.read([overlapping, following], in: journal, at: end.addingTimeInterval(24 * 60 * 60))
            let pending = try await journal.pendingDeliveryIDs()
            let event = try #require(pending.first)
            let attempt = try #require(await journal.prepareAttempt(event))
            let targets = try await journal.loadAttempt(event).commitment.targetIntent.targets
            let consent = try #require(UUID(uuidString: plan.windows[0].consentId))
            #expect(pending.count == 1 && targets.map(\.consentID) == [consent])
            #expect(String(decoding: attempt.bytes, as: UTF8.self).contains(overlapping.uuid.uuidString.lowercased()))
        }
    }
}

#endif
