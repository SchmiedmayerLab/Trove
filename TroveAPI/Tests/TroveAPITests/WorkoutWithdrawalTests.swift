//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

#if canImport(HealthKit)

import CoreLocation
import Foundation
import GroveHealthKit
import GroveHealthKitFHIR
import HealthKit
import Testing
@testable import TroveAPIClient
@testable import TroveHealthKit


struct WorkoutWithdrawalTests {
    private typealias Fixture = HeartRatePlannerFixture

    private static func plan(routes: Bool) -> Components.Schemas.ParticipantCollectionPlan {
        var plan = Fixture.plan()
        plan.windows[0].requirements[0].profile = CollectionObservationProfile.workout.rawValue
        plan.windows[0].requirements[0].sourceTypeIdentifier = "HKWorkoutTypeIdentifier"
        plan.windows[0].requirements[0].includeWorkoutRoutes = routes
        return plan
    }

    private static func collect(route: HKWorkoutRoute?, state: ParticipantCollectionState, in journal: EventDeliveryJournal) async throws {
        let acquisition = try HealthKitAcquisition(journal: journal, scope: DeliveryFixture.scope) {}
        let workout = HKWorkout(activityType: .running, start: Fixture.date(125), end: Fixture.date(150))
        let plan = try await journal.healthKitQueryPlan(for: DeliveryFixture.sourceID, state: state, at: Fixture.liveStart)
        for query in plan.liveQueries {
            _ = try await acquisition.collect(
                localID: DeliveryFixture.epoch,
                application: .init(name: "Trove Test", bundleIdentifier: "org.trove.test", version: "1"),
                host: .init(operatingSystemVersion: "27.2"),
                selection: .init(queryID: query.checkpoint.queryID, state: state)
            ) { definition, _ in
                .init(
                    added: definition.stream == .workout ? [workout] : route.map { [$0] } ?? [],
                    deletedIDs: [],
                    nextAnchor: QueryAnchor(HKQueryAnchor(fromValue: 1)),
                    readRoute: { route in
                        try await HealthKitRecordingFile.workoutRoute(
                            route, locations: locations(), relativePath: "recordings/route.csv", maximumByteCount: 4096
                        )
                    }
                )
            }
        }
    }

    private static func locations() -> AsyncThrowingStream<CLLocation, any Error> {
        AsyncThrowingStream { continuation in
            for offset in [125.0, 150] { continuation.yield(WorkoutRouteFixture.location(at: Fixture.date(offset))) }
            continuation.finish()
        }
    }

    /// The first study requests workouts with routes, the second one workouts alone.
    @Test(arguments: [true, false])
    func workoutIsSentForTheOtherStudyAndTheRouteIsRemoved(hasRoute: Bool) async throws {
        let definition = try HealthKitQueryDefinition(profile: .workout, kind: .live, start: Fixture.liveStart)
        try await DeliveryFixture.withJournal(query: definition.encoded()) { journal, _ in
            let withdrawn = Self.plan(routes: true), active = Self.plan(routes: false)
            let state = try await Fixture.retain([withdrawn, active], in: journal)
            let route = try hasRoute ? WorkoutRouteFixture.sample(start: Fixture.date(125), end: Fixture.date(150), count: 2) : nil
            try await Self.collect(route: route, state: state, in: journal)
            let before = try await journal.pendingDeliveryIDs()
            #expect(before.count == (hasRoute ? 2 : 1))
            var files: [URL] = []
            for id in before {
                for file in try await journal.recordingReferences(for: id) { files.append(try await journal.recordingURL(for: file.id)) }
            }
            #expect(files.count == (hasRoute ? 1 : 0))

            try await journal.confirmWithdrawals(of: [#require(UUID(uuidString: withdrawn.enrollmentId))], state: state)
            let after = try await journal.pendingDeliveryIDs()
            #expect(after.count == 1)
            let attempt = try await journal.loadAttempt(#require(after.first))
            #expect(attempt.recordings.isEmpty)
            let targets = attempt.commitment.targetIntent.targets
            #expect(try targets.map(\.consentID) == [#require(UUID(uuidString: active.windows[0].consentId))])
            #expect(targets.first?.outputFullURLs.isEmpty == false)
            #expect(files.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
        }
    }
}

#endif
