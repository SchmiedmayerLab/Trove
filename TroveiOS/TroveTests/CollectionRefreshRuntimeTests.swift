//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import Grove
import Observation
import Testing
@testable import Trove
import TroveSensorKit
import UIKit


@MainActor
@Suite(.timeLimit(.minutes(1)))
struct CollectionRefreshRuntimeTests {
    enum RegistrationFailure: Error {
        case profileMissing
        case transport
    }

    @Test
    func backgroundOpportunityRefreshesPlansAndSchedulesTheNext() async throws {
        let fixture = try Fixture()
        let runtime = fixture.runtime()
        runtime.start()
        await fixture.waitForSubmission()
        #expect(fixture.registrations == 1)
        let first = try #require(fixture.submissions.first)
        #expect(first.timeIntervalSince(fixture.now) == CollectionRefreshRuntime.backgroundInterval)
        let outcome = try await fixture.runBackground()
        #expect(outcome == true)
        #expect(fixture.actions == [.refreshPlans])
        #expect(fixture.submissions.count >= 2)
        await runtime.stop()
        #expect(fixture.cancellations >= 1)
    }

    @Test
    func refreshNotificationRunsTheSameRefresh() async throws {
        let fixture = try Fixture()
        let runtime = fixture.runtime()
        runtime.start()
        let wake = ["aps": ["content-available": 1]]
        #expect(await runtime.receiveTestNotification(wake) == .noData)
        runtime.receiveUpdatedDeviceToken(Data(repeating: 0x42, count: 32))
        await fixture.waitForUpload()
        #expect(await runtime.receiveTestNotification([:]) == .noData)
        #expect(await runtime.receiveTestNotification(wake) == .newData)
        fixture.status = .unavailable
        #expect(await runtime.receiveTestNotification(["aps": ["content-available": 1]]) == .failed)
        #expect(fixture.actions == [.refreshPlans, .refreshPlans])
        await runtime.stop()
    }

    @Test(arguments: [false, true])
    func pendingWakeIsDiscardedOnAccountSwitchOrLogout(logoutFirst: Bool) async throws {
        let fixture = try Fixture()
        try await fixture.confirmRegistrationBeforeColdLaunch()
        let first = try #require(fixture.session)
        let second = try Fixture.snapshot()
        fixture.holdUploads = true
        let runtime = fixture.runtime()
        runtime.start()
        runtime.receiveUpdatedDeviceToken(Fixture.device)
        await fixture.waitForUpload()
        let wake = Task { await runtime.receiveTestNotification(Fixture.wake) }
        await fixture.waitForWake()

        fixture.replaceSession(logoutFirst ? nil : second)
        #expect(await runtime.receiveTestNotification(Fixture.wake) == .noData)
        #expect(await wake.value == .noData)
        #expect(fixture.owner == nil)
        fixture.session = second
        runtime.registrationOpportunity()
        fixture.completeUpload()
        await fixture.waitForUpload()
        #expect(fixture.uploads.map(\.session).suffix(2) == [first, second])
        #expect(await runtime.receiveTestNotification(Fixture.wake) == .noData)
        fixture.completeUpload()
        await runtime.stop()
        #expect(fixture.readSessions.isEmpty)
    }

    @Test
    func coldLaunchWithADifferentAccountAndAnUncertainTransferCannotReplayTheWake() async throws {
        let fixture = try Fixture()
        try await fixture.confirmRegistrationBeforeColdLaunch()
        let first = try #require(fixture.session)
        fixture.replaceSession(try Fixture.snapshot())
        fixture.holdUploads = true

        let secondRuntime = fixture.runtime()
        secondRuntime.start()
        // The initial wake can arrive before the token callback or any attempt to transfer.
        #expect(await secondRuntime.receiveTestNotification(Fixture.wake) == .noData)
        secondRuntime.receiveUpdatedDeviceToken(Fixture.device)
        await fixture.waitForUpload()
        #expect(fixture.owner == nil)
        fixture.completeUpload(throwing: RegistrationFailure.transport)
        await secondRuntime.stop()

        fixture.session = first
        let firstRuntime = fixture.runtime()
        firstRuntime.start()
        #expect(await firstRuntime.receiveTestNotification(Fixture.wake) == .noData)
        await firstRuntime.stop()
        #expect(fixture.readSessions.isEmpty)
    }

    @Test(arguments: [false, true])
    func lateRegistrationCannotReplayAnExpiredOrCancelledWake(cancel: Bool) async throws {
        let fixture = try Fixture()
        try await fixture.confirmRegistrationBeforeColdLaunch()
        fixture.holdUploads = true
        let runtime = fixture.runtime()
        runtime.start()
        runtime.receiveUpdatedDeviceToken(Fixture.device)
        await fixture.waitForUpload()
        let wake = Task { await runtime.receiveTestNotification(Fixture.wake) }
        await fixture.waitForWake()

        if cancel { wake.cancel() } else { fixture.expireWake() }
        #expect(await wake.value == .noData)
        fixture.completeUpload()
        await runtime.stop()
        #expect(fixture.readSessions.isEmpty)
    }

    @Test(arguments: [RegistrationFailure.profileMissing, .transport])
    func aFailedFirstRegistrationRetriesOnAnOpportunity(failure: RegistrationFailure) async throws {
        let fixture = try Fixture()
        fixture.holdUploads = true
        let runtime = fixture.runtime()
        runtime.start()
        runtime.receiveUpdatedDeviceToken(Fixture.device)
        await fixture.waitForUpload()
        // A token callback by itself should not queue a duplicate in flight.
        runtime.receiveUpdatedDeviceToken(Fixture.device)
        #expect(await runtime.receiveTestNotification(Fixture.wake) == .noData)
        fixture.completeUpload(throwing: failure)
        // The opportunity can race the completion of the failed request.
        switch failure {
        case .profileMissing:
            runtime.registrationOpportunity()
        case .transport:
            fixture.updateConnectivity(false)
            fixture.updateConnectivity(true)
        }
        await fixture.waitForUpload()
        runtime.registrationOpportunity()
        runtime.registrationOpportunity()
        fixture.completeUpload()
        await fixture.waitForOwner()
        runtime.registrationOpportunity()
        #expect(fixture.uploads.count == 2)
        #expect(fixture.uploads.allSatisfy { $0.session == fixture.session })
        await runtime.stop()
        #expect(fixture.uploads.count == 2)
    }

    @Test
    func interruptedSensorStopsAreRetriedAndOrdinaryFailuresDoNotSkipTheNextSensor() async throws {
        let sensors: [SensorKitCollectionSource] = [.onWrist, .pedometer]
        var attempted: [SensorKitCollectionSource] = []
        var recording = Set(sensors)
        // An already-persisted revocation retains no sensors, even if the plan still selects both.
        await #expect(throws: CancellationError.self) {
            try await SensorDataConfiguration.stopRecording(
                configured: sensors,
                retaining: sensors,
                sourceRevoked: true,
                checkSession: { if !attempted.isEmpty { throw CancellationError() } }
            ) { source, _ in
                attempted.append(source)
                recording.remove(source)
            }
        }
        #expect(recording == [.pedometer])
        attempted.removeAll()
        recording = Set(sensors)
        await #expect(throws: RegistrationFailure.transport) {
            try await SensorDataConfiguration.stopRecording(
                configured: sensors,
                retaining: sensors,
                sourceRevoked: true,
                stop: { source, _ in
                    attempted.append(source)
                    if source == .onWrist { throw RegistrationFailure.transport }
                    recording.remove(source)
                }
            )
        }
        #expect(attempted == sensors)
        #expect(recording == [.onWrist])
        try await SensorDataConfiguration.stopRecording(
            configured: sensors,
            retaining: sensors,
            sourceRevoked: true,
            stop: { source, _ in recording.remove(source) }
        )
        #expect(recording.isEmpty)
    }

    @Test
    func aLostNotificationIsCoveredByTheNextBackgroundOpportunity() async throws {
        let fixture = try Fixture()
        let runtime = fixture.runtime()
        runtime.start()
        // The server's notification never arrives; the scheduled opportunity still refreshes.
        #expect(try await fixture.runBackground() == true)
        #expect(fixture.actions == [.refreshPlans])
        await runtime.stop()
    }

    @Test
    func repeatedFailuresReportFailureAndKeepScheduling() async throws {
        let fixture = try Fixture()
        fixture.status = .unavailable
        let runtime = fixture.runtime()
        runtime.start()
        await fixture.waitForSubmission()
        for attempt in 1...3 {
            #expect(try await fixture.runBackground() == false)
            #expect(fixture.actions.count == attempt)
            #expect(fixture.submissions.count >= attempt + 1)
        }
        fixture.status = .ready
        #expect(try await fixture.runBackground() == true)
        await runtime.stop()
    }

    @Test
    func withoutAnAccountNothingRefreshesOrRegisters() async throws {
        let fixture = try Fixture(signedIn: false)
        let runtime = fixture.runtime()
        runtime.start()
        #expect(await runtime.receiveTestNotification([:]) == .noData)
        #expect(try await fixture.runBackground() == false)
        runtime.receiveUpdatedDeviceToken(Data([0xab, 0x01]))
        #expect(fixture.actions.isEmpty && fixture.uploads.isEmpty)
        await runtime.stop()
    }

    @Test
    func deviceTokenIsRegisteredOncePerAccountAndToken() async throws {
        let fixture = try Fixture()
        let runtime = fixture.runtime()
        runtime.start()
        await fixture.waitForSubmission()
        #expect(fixture.tokenRequests == 1)
        runtime.receiveUpdatedDeviceToken(Data([0xab, 0x01, 0xff, 0x10]))
        await fixture.waitForUpload()
        runtime.receiveUpdatedDeviceToken(Data([0xab, 0x01, 0xff, 0x10]))
        #expect(fixture.uploads.map(\.token) == ["ab01ff10"])
        fixture.session = try Fixture.snapshot()
        #expect(await runtime.receiveTestNotification(["aps": ["content-available": 1]]) == .noData)
        runtime.receiveUpdatedDeviceToken(Data([0xab, 0x01, 0xff, 0x10]))
        await fixture.waitForUpload()
        #expect(fixture.uploads.map(\.token) == ["ab01ff10", "ab01ff10"])
        #expect(fixture.uploads.last?.session == fixture.session)
        await runtime.stop()
    }
}


extension CollectionRefreshRuntimeTests {
    @MainActor
    @Observable
    final class Fixture {
        static let device = Data(repeating: 0x42, count: 32)
        static let wake = ["aps": ["content-available": 1]]

        var session: KeycloakSessionSnapshot?
        var lifecycle = KeycloakSessionLifecycle()
        var status: HealthDataStatus = .ready
        var refresh: (@MainActor (KeycloakSessionSnapshot) async throws -> HealthDataStatus)?
        @ObservationIgnored private(set) weak var model: HealthDataModel?
        var actions: [HealthDataModel.Action] = []
        var readSessions: [KeycloakSessionSnapshot] = []
        var owner: String?
        var failConfirmationSave = false
        var holdUploads = false
        private var pendingUpload: CheckedContinuation<Void, any Error>?
        var registrations = 0
        var cancellations = 0
        var tokenRequests = 0
        var submissions: [Date] = []
        var uploads: [(token: String, session: KeycloakSessionSnapshot)] = []
        var wakeClock: ContinuousClock.Instant?
        let now = Date(timeIntervalSinceReferenceDate: 1_000_000)
        private var handler: (@MainActor (CollectionRefreshRuntime.BackgroundRun) -> Void)?
        private let submitted = AsyncStream<Void>.makeStream()
        private let uploaded = AsyncStream<Void>.makeStream()
        private let confirmed = AsyncStream<Void>.makeStream()
        private let failedSave = AsyncStream<Void>.makeStream()
        private let waitingForWake = AsyncStream<(ContinuousClock.Instant, AsyncStream<Void>.Continuation)>.makeStream()
        private var wakeDeadline: AsyncStream<Void>.Continuation?
        private let requestedToken = AsyncStream<Void>.makeStream()
        private var connectivity = AsyncStream<Bool>.makeStream()

        init(signedIn: Bool = true) throws { session = signedIn ? try Self.snapshot() : nil }

        static func snapshot() throws -> KeycloakSessionSnapshot {
            .init(generation: UUID(), issuer: try #require(URL(string: "https://identity.example/realm")), subject: UUID().uuidString)
        }

        func runtime() -> CollectionRefreshRuntime {
            connectivity = AsyncStream<Bool>.makeStream()
            let model = HealthDataModel(transport: .init(session: { self.session }, run: { action, session in
                self.actions.append(action)
                self.readSessions.append(session)
                if let refresh = self.refresh {
                    return try await refresh(session)
                }
                return self.status
            }))
            self.model = model
            let devices = CollectionRefreshRuntime.Devices(
                requestToken: {
                    self.tokenRequests += 1
                    self.requestedToken.continuation.yield(())
                },
                upload: { token, session in
                    self.uploads.append((token, session))
                    self.uploaded.continuation.yield(())
                    if self.holdUploads {
                        try await withCheckedThrowingContinuation { self.pendingUpload = $0 }
                    }
                },
                connectivity: { self.connectivity.stream }
            )
            let owner = CollectionRefreshRuntime.RegistrationOwner(
                load: { self.owner },
                save: { owner, session in
                    guard self.session == session else { throw CancellationError() }
                    if self.failConfirmationSave {
                        self.failedSave.continuation.yield(())
                        throw CocoaError(.fileWriteNoPermission)
                    }
                    self.owner = owner
                    self.confirmed.continuation.yield(())
                }
            )
            return CollectionRefreshRuntime(
                model: model,
                devices: devices,
                scheduler: scheduler(),
                now: { self.now },
                registrationOwner: owner,
                restoration: { self.lifecycle.restoration },
                wakeClock: { self.wakeClock ?? .now }
            ) { [waitingForWake] deadline in
                let timeout = AsyncStream<Void>.makeStream()
                waitingForWake.continuation.yield((deadline, timeout.continuation))
                for await _ in timeout.stream { break }
            }
        }

        private func scheduler() -> CollectionRefreshRuntime.Scheduler {
            .init(
                register: { handler in
                    self.registrations += 1
                    self.handler = handler
                    return true
                },
                submit: { date in
                    self.submissions.append(date)
                    self.submitted.continuation.yield(())
                },
                cancel: { self.cancellations += 1 }
            )
        }

        func confirmRegistrationBeforeColdLaunch() async throws {
            let previous = try #require(session)
            let runtime = runtime()
            runtime.start()
            runtime.receiveUpdatedDeviceToken(Self.device)
            await waitForUpload()
            await waitForOwner()
            await runtime.stop()
            beginRetainedRestoration()
            try finishSignIn(as: previous, retained: true)
        }

        func beginRetainedRestoration() {
            lifecycle = KeycloakSessionLifecycle()
        }

        func replaceSession(_ next: KeycloakSessionSnapshot?) {
            owner = nil
            session = next
        }

        func finishSignIn(as account: KeycloakSessionSnapshot, retained: Bool) throws {
            if !retained {
                owner = nil
                lifecycle.invalidate()
            }
            try lifecycle.install(subject: account.subject, issuer: account.issuer, for: lifecycle.generation, restoring: retained)
            session = lifecycle.snapshot
        }

        func completeUpload(throwing error: (any Error)? = nil) {
            let upload = pendingUpload
            pendingUpload = nil
            if let error { upload?.resume(throwing: error) } else { upload?.resume() }
        }

        func updateConnectivity(_ connected: Bool) { connectivity.continuation.yield(connected) }
        func expireWake() { wakeDeadline?.yield(()) }
        func waitForTokenRequest() async { for await _ in requestedToken.stream { break } }
        @discardableResult
        func waitForWake() async -> ContinuousClock.Instant? {
            var waiting = waitingForWake.stream.makeAsyncIterator()
            guard let (deadline, timeout) = await waiting.next() else {
                return nil
            }
            wakeDeadline = timeout
            return deadline
        }
        func waitForOwner() async { for await _ in confirmed.stream { break } }
        func waitForFailedSave() async { for await _ in failedSave.stream { break } }

        /// Delivers one background opportunity and returns the success it reported.
        func runBackground() async throws -> Bool {
            let handler = try #require(handler)
            return await withCheckedContinuation { continuation in
                handler(.init(setExpirationHandler: { _ in }, complete: { continuation.resume(returning: $0) }))
            }
        }

        func waitForSubmission() async { for await _ in submitted.stream { break } }
        func waitForUpload() async { for await _ in uploaded.stream { break } }
    }
}


extension CollectionRefreshRuntimeTests {
    @Test
    func aNewSignInForTheSameAccountMustConfirmRegistrationAgain() async throws {
        let fixture = try Fixture()
        try await fixture.confirmRegistrationBeforeColdLaunch()
        let previous = try #require(fixture.session)
        try fixture.finishSignIn(as: previous, retained: false)
        let current = try #require(fixture.session)
        #expect(current.subject == previous.subject)
        #expect(current.generation != previous.generation)
        #expect(fixture.owner == nil)
        let runtime = fixture.runtime()
        runtime.start()
        #expect(await runtime.receiveTestNotification(Fixture.wake) == .noData)
        #expect(fixture.readSessions.isEmpty)
        await runtime.stop()
    }

    @Test
    func failedConfirmationStorageBlocksWakeUntilRetrySucceeds() async throws {
        let fixture = try Fixture()
        fixture.failConfirmationSave = true
        let runtime = fixture.runtime()
        runtime.start()
        runtime.receiveUpdatedDeviceToken(Fixture.device)
        await fixture.waitForFailedSave()
        #expect(fixture.owner == nil)
        #expect(await runtime.receiveTestNotification(Fixture.wake) == .noData)
        #expect(fixture.readSessions.isEmpty)

        fixture.failConfirmationSave = false
        runtime.registrationOpportunity()
        await fixture.waitForOwner()
        #expect(await runtime.receiveTestNotification(Fixture.wake) == .newData)
        #expect(fixture.uploads.count == 2)
        await runtime.stop()
    }
}


extension CollectionRefreshRuntime {
    func receiveTestNotification(_ payload: [AnyHashable: Any]) async -> BackgroundFetchResult {
        await Self.$receivedNotification.withValue(notificationReceipt(for: payload)) {
            await receiveRemoteNotification(payload)
        }
    }
}
