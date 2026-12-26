//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import Testing
@testable import Trove
import TroveAPIClient
import TroveSensorKit
import UIKit


@MainActor
private final class RestrictionFailureProbe {
    enum Step: Equatable { case stop(SensorKitCollectionSource), discover }
    enum ReaderFailure: Error { case repeatable }

    var serverWithdrewSecondEnrollment = false
    var steps: [Step] = []
    private let journal: EventDeliveryJournal

    init(journal: EventDeliveryJournal) {
        self.journal = journal
    }

    func refresh(checkSession: @escaping @MainActor @Sendable () throws -> Void) async throws -> HealthDataStatus {
        let recording = SensorDataConfiguration.Recording(configured: { [.onWrist, .pedometer] }, stop: { sensor, validate in
            try validate()
            self.steps.append(.stop(sensor))
            if sensor == .onWrist { throw ReaderFailure.repeatable }
        })
        do {
            _ = try await HealthDataSession.runCollectionAdapters(
                .refreshPlans,
                journal: journal,
                recording: recording,
                authority: .init(
                    scope: journal.scope,
                    checkSession: checkSession,
                    discover: discover,
                    makeClient: { throw ReaderFailure.repeatable }
                ),
                adapters: { _ in
                    Issue.record("Reader failure must skip normal adapters")
                    return []
                }
            )
            Issue.record("Expected the original reader failure")
            return .ready
        } catch ReaderFailure.repeatable {
            throw ReaderFailure.repeatable
        }
    }

    private func discover() async throws -> Bool {
        steps.append(.discover)
        if serverWithdrewSecondEnrollment {
            let state = try await journal.collectionState()
            let withdrawn = try ParticipantCollectionSnapshot(plans: [], enrollmentIDs: [])
            try await journal.retainCollectionSnapshot(withdrawn, replacing: state)
        }
        return true
    }
}


extension CollectionRefreshRuntimeTests {
    @Test(arguments: [false, true])
    func backgroundStartupPreservesSurvivingSensorAcrossRestore(startWithPendingRestoration: Bool) async throws {
        let fixture = try Fixture()
        let owner = try #require(fixture.session)
        let withdrawn = try sensorPlan(for: ["SRSensor.onWristState", "SRSensor.pedometerData"])
        let surviving = try sensorPlan(for: ["SRSensor.onWristState"])
        let withdrawnID = try #require(UUID(uuidString: withdrawn.enrollmentId))
        try await withPreparedJournal(for: owner, prepare: { journal in
            try await retain([withdrawn, surviving], in: journal)
            try await journal.stopCollection(for: withdrawnID)
        }) { scope, url in
            try await assertBackgroundStartup(fixture: fixture, owner: owner, scope: scope, url: url, restoring: startWithPendingRestoration)
        }
    }

    private func assertBackgroundStartup(
        fixture: Fixture, owner: KeycloakSessionSnapshot, scope: EventDeliveryJournal.Scope, url: URL, restoring: Bool
    ) async throws {
        let enteredForegroundCheck = AsyncStream<Void>.makeStream()
        let observedPendingRestore = AsyncStream<Void>.makeStream()
        var stopped: [SensorKitCollectionSource] = []
        if restoring { fixture.session = nil }
        let transport = HealthDataModel.Transport(
            session: { fixture.session },
            run: { _, _ in
                Issue.record("A background launch must not enter foreground sync")
                return .ready
            },
            openRecordingJournal: { expectedScope in
                try #require(scope == expectedScope)
                return try EventDeliveryJournal(url: url, scope: expectedScope, mode: .openExisting)
            }
        )
        let runtime = SensorDataRuntime(
            model: HealthDataModel(transport: transport),
            recording: .init(configured: { [.onWrist, .pedometer] }, stop: { sensor, checkSession in
                try checkSession()
                stopped.append(sensor)
            }),
            scheduler: nil,
            isRestoringSession: {
                let pending = fixture.lifecycle.restoration == .pending
                if pending { observedPendingRestore.continuation.yield(()) }
                return pending
            },
            isEnabled: { true }
        )
        runtime.start(notificationCenter: NotificationCenter(), isForeground: {
            enteredForegroundCheck.continuation.yield(())
            return false
        })
        if restoring {
            for await _ in observedPendingRestore.stream { break }
            #expect(stopped.isEmpty)
            try fixture.finishSignIn(as: owner, retained: true)
        }
        for await _ in enteredForegroundCheck.stream { break }
        await runtime.stop()
        #expect(stopped == [.pedometer])
    }

    @Test
    func repeatedReaderFailureCannotHideANewWithdrawal() async throws {
        let fixture = try Fixture()
        let owner = try #require(fixture.session)
        let withdrawn = try sensorPlan(for: ["SRSensor.onWristState"])
        let laterWithdrawn = try sensorPlan(for: ["SRSensor.pedometerData"])
        let firstID = try #require(UUID(uuidString: withdrawn.enrollmentId))
        let laterID = try #require(UUID(uuidString: laterWithdrawn.enrollmentId))
        try await withPreparedJournal(for: owner, prepare: { journal in
            try await retain([withdrawn, laterWithdrawn], in: journal)
            try await journal.stopCollection(for: firstID)
        }) { scope, url in
            let journal = try EventDeliveryJournal(url: url, scope: scope, mode: .openExisting)
            let probe = RestrictionFailureProbe(journal: journal)
            fixture.refresh = { [weak fixture] captured in
                try await probe.refresh {
                    try CollectionRefreshDeadline.check()
                    guard fixture?.session == captured else { throw CancellationError() }
                }
            }
            let runtime = fixture.runtime()
            runtime.start()
            runtime.receiveUpdatedDeviceToken(Fixture.device)
            await fixture.waitForOwner()
            #expect(await runtime.receiveTestNotification(Fixture.wake) == .failed)
            #expect(probe.steps == [.stop(.onWrist), .discover])
            probe.serverWithdrewSecondEnrollment = true
            #expect(await runtime.receiveTestNotification(Fixture.wake) == .failed)
            #expect(probe.steps == [
                .stop(.onWrist), .discover, .stop(.onWrist), .discover, .stop(.pedometer)
            ])
            await runtime.stop()
            let state = try await journal.collectionState()
            await journal.close()
            #expect(state.stoppedEnrollmentIDs == [firstID, laterID])
            #expect(try state.snapshot?.ongoing().permitsSensorKitAcquisition == false)
        }
    }

    @Test
    func endedEnrollmentStopsRecordingWhileItsSensorStaysReadable() throws {
        let ended = try sensorPlan(for: ["SRSensor.onWristState"], ended: true)
        let ongoing = try sensorPlan(for: ["SRSensor.pedometerData"])
        let plans = [ended, ongoing]
        let snapshot = try ParticipantCollectionSnapshot(plans: plans, enrollmentIDs: plans.compactMap { UUID(uuidString: $0.enrollmentId) })
        let recording = SensorDataConfiguration.Recording(configured: { [.onWrist, .pedometer] }, stop: { _, _ in })
        #expect(SensorKitCollectionSource.onWrist.isPermitted(by: snapshot))
        #expect(try recording.unpermitted(retaining: snapshot) == [.onWrist])
    }

    func retain(_ plans: [Components.Schemas.ParticipantCollectionPlan], in journal: EventDeliveryJournal) async throws {
        let snapshot = try ParticipantCollectionSnapshot(plans: plans, enrollmentIDs: plans.compactMap { UUID(uuidString: $0.enrollmentId) })
        try await journal.retainCollectionSnapshot(snapshot, replacing: journal.collectionState())
    }
}
