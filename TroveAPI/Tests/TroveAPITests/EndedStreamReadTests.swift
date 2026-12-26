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


struct EndedStreamReadTests {
    private typealias Fixture = HeartRatePlannerFixture

    private actor Reads {
        private var streams: Set<HealthKitQueryDefinition.Stream> = []
        private(set) var count = 0

        func record(_ stream: HealthKitQueryDefinition.Stream, added: [HKSample] = []) -> HealthKitAcquisition.Delta {
            streams.insert(stream)
            count += 1
            return .init(added: added, deletedIDs: [], nextAnchor: QueryAnchor(HKQueryAnchor(fromValue: 1)))
        }

        func take() -> Set<HealthKitQueryDefinition.Stream> {
            defer { streams = [] }
            return streams
        }
    }

    private static func read(
        in journal: EventDeliveryJournal,
        at now: Date,
        build: String = "1",
        streams: Set<HealthKitQueryDefinition.Stream> = [.heartRate, .bodyWeight],
        manually: Bool = false
    ) async throws -> Set<HealthKitQueryDefinition.Stream> {
        let reads = Reads()
        let acquisition = try HealthKitAcquisition(journal: journal, scope: DeliveryFixture.scope) {}
        let progress = try await acquisition.catchUp(
            localID: DeliveryFixture.epoch,
            application: .init(name: "Trove Test", bundleIdentifier: "org.trove.test", version: "1", build: build),
            host: .init(operatingSystemVersion: "27.2"),
            streams: streams,
            includingRecentlyRead: manually,
            at: now
        ) { definition, _ in await reads.record(definition.stream) }
        #expect(progress == .caughtUp)
        return await reads.take()
    }

    private static func plan(_ profile: CollectionObservationProfile, end: Date?) throws -> Components.Schemas.ParticipantCollectionPlan {
        var plan = Fixture.plan()
        plan.endsAt = end
        plan.windows[0].end = end
        plan.windows[0].requirements[0].end = end
        plan.windows[0].requirements[0].profile = profile.rawValue
        plan.windows[0].requirements[0].sourceTypeIdentifier = try #require(profile.nativeSourceTypeIdentifier)
        return plan
    }

    @Test
    func aStreamWithoutAnOpenWindowIsReadOnceADayAndAfterAnUpdate() async throws {
        try await DeliveryFixture.withJournal(query: Fixture.definition()) { journal, _ in
            _ = try await Fixture.retain([Self.plan(.heartRate, end: Fixture.date(200)), Self.plan(.bodyWeight, end: nil)], in: journal)
            let end = Fixture.date(200), hour: TimeInterval = 3600
            #expect(try await Self.read(in: journal, at: end.addingTimeInterval(-1)) == [.heartRate, .bodyWeight])
            #expect(try await Self.read(in: journal, at: end) == [.heartRate, .bodyWeight])
            #expect(try await Self.read(in: journal, at: end + hour) == [.bodyWeight])
            #expect(try await Self.read(in: journal, at: end + 23 * hour) == [.bodyWeight])
            #expect(try await Self.read(in: journal, at: end + 24 * hour) == [.heartRate, .bodyWeight])
            #expect(try await Self.read(in: journal, at: end + 25 * hour) == [.bodyWeight])
            #expect(try await Self.read(in: journal, at: end + 25 * hour, build: "2") == [.heartRate, .bodyWeight])
            #expect(try await Self.read(in: journal, at: end + 26 * hour, build: "2") == [.bodyWeight])
        }
    }

    @Test
    func aSyncTheParticipantStartsReadsAnEndedStreamRightAway() async throws {
        try await DeliveryFixture.withJournal(query: Fixture.definition()) { journal, _ in
            let end = Fixture.date(200)
            _ = try await Fixture.retain([Self.plan(.heartRate, end: end), Self.plan(.bodyWeight, end: end)], in: journal)
            #expect(try await Self.read(in: journal, at: end) == [.heartRate, .bodyWeight])
            #expect(try await Self.read(in: journal, at: end + 60).isEmpty)
            #expect(try await Self.read(in: journal, at: end + 120, manually: true) == [.heartRate, .bodyWeight])
            #expect(try await Self.read(in: journal, at: end + 180).isEmpty)
        }
    }

    @Test
    func newAccessReadsAnEndedStreamRightAway() async throws {
        try await DeliveryFixture.withJournal(query: Fixture.definition()) { journal, _ in
            let end = Fixture.date(200)
            _ = try await Fixture.retain([Self.plan(.heartRate, end: end), Self.plan(.bodyWeight, end: end)], in: journal)
            #expect(try await Self.read(in: journal, at: end, streams: [.heartRate]) == [.heartRate])
            #expect(try await Self.read(in: journal, at: end + 60) == [.bodyWeight])
            #expect(try await Self.read(in: journal, at: end + 120).isEmpty)
        }
    }

    /// A stream that fails is reported and read again; it neither ends the pass for the others nor counts as read.
    @Test
    func aFailedStreamEndsOnlyItsOwnQueries() async throws {
        try await DeliveryFixture.withJournal(query: Fixture.definition()) { journal, _ in
            let end = Fixture.date(200)
            _ = try await Fixture.retain([Self.plan(.heartRate, end: end), Self.plan(.bodyWeight, end: end)], in: journal)
            let reads = Reads()
            let acquisition = try HealthKitAcquisition(journal: journal, scope: DeliveryFixture.scope) {}
            await #expect(throws: HealthKitAcquisition.AcquisitionError.unsupportedDelta) {
                try await acquisition.catchUp(
                    localID: DeliveryFixture.epoch,
                    application: .init(name: "Trove Test", bundleIdentifier: "org.trove.test", version: "1", build: "1"),
                    host: .init(operatingSystemVersion: "27.2"),
                    streams: [.heartRate, .bodyWeight],
                    at: end
                ) { definition, _ in
                    if definition.stream == .heartRate { throw HealthKitAcquisition.AcquisitionError.unsupportedDelta }
                    return await reads.record(definition.stream)
                }
            }
            #expect(await reads.take() == [.bodyWeight])
            #expect(try await Self.read(in: journal, at: end + 60) == [.heartRate])
        }
    }

    /// Every other stream would meet the same refusal, so nothing more is read until delivery frees space.
    @Test
    func aFullJournalEndsThePass() async throws {
        try await DeliveryFixture.withJournal(limits: .init(maximumEvents: 1), query: Fixture.definition()) { journal, _ in
            _ = try await Fixture.retain([Self.plan(.heartRate, end: nil), Self.plan(.bodyWeight, end: nil)], in: journal)
            let reads = Reads()
            let acquisition = try HealthKitAcquisition(journal: journal, scope: DeliveryFixture.scope) {}
            await #expect(throws: EventDeliveryJournal.JournalError.capacityExceeded) {
                try await acquisition.catchUp(
                    localID: DeliveryFixture.epoch,
                    application: .init(name: "Trove Test", bundleIdentifier: "org.trove.test", version: "1"),
                    host: .init(operatingSystemVersion: "27.2"),
                    streams: [.heartRate, .bodyWeight],
                    at: Fixture.liveStart
                ) { definition, _ in
                    let isHeartRate = definition.stream == .heartRate
                    let unit: HKUnit = isHeartRate ? .count().unitDivided(by: .minute()) : .gramUnit(with: .kilo)
                    let sample = HKQuantitySample(
                        type: HKQuantityType(isHeartRate ? .heartRate : .bodyMass),
                        quantity: HKQuantity(unit: unit, doubleValue: 72),
                        start: definition.start,
                        end: definition.start
                    )
                    return await reads.record(definition.stream, added: [sample])
                }
            }
            // The first page is queued, the second is refused, and no third one is read.
            #expect(await reads.count == 2)
            #expect(try await journal.pendingDeliveryIDs().count == 1)
        }
    }

    /// Free space does not help a record above a fixed limit, so it must not hold back the other streams.
    @Test
    func aRecordAboveTheLimitEndsOnlyItsOwnStream() async throws {
        try await DeliveryFixture.withJournal(query: Fixture.definition()) { journal, _ in
            _ = try await Fixture.retain([Self.plan(.heartRate, end: nil), Self.plan(.bodyWeight, end: nil)], in: journal)
            let reads = Reads()
            let acquisition = try HealthKitAcquisition(journal: journal, scope: DeliveryFixture.scope) {}
            await #expect(throws: EventDeliveryJournal.JournalError.recordTooLarge) {
                try await acquisition.catchUp(
                    localID: DeliveryFixture.epoch,
                    application: .init(name: "Trove Test", bundleIdentifier: "org.trove.test", version: "1"),
                    host: .init(operatingSystemVersion: "27.2"),
                    streams: [.heartRate, .bodyWeight]
                ) { definition, _ in
                    if definition.stream == .heartRate { throw EventDeliveryJournal.JournalError.recordTooLarge }
                    return await reads.record(definition.stream)
                }
            }
            #expect(await reads.take() == [.bodyWeight])
        }
    }

    @Test
    func cancellationEndsThePassForEveryStream() async throws {
        try await DeliveryFixture.withJournal(query: Fixture.definition()) { journal, _ in
            _ = try await Fixture.retain([Self.plan(.heartRate, end: nil), Self.plan(.bodyWeight, end: nil)], in: journal)
            let reads = Reads()
            let acquisition = try HealthKitAcquisition(journal: journal, scope: DeliveryFixture.scope) {}
            await #expect(throws: CancellationError.self) {
                try await acquisition.catchUp(
                    localID: DeliveryFixture.epoch,
                    application: .init(name: "Trove Test", bundleIdentifier: "org.trove.test", version: "1"),
                    host: .init(operatingSystemVersion: "27.2"),
                    streams: [.heartRate, .bodyWeight]
                ) { definition, _ in
                    _ = await reads.record(definition.stream)
                    throw CancellationError()
                }
            }
            #expect(await reads.take().count == 1)
        }
    }
}

#endif
