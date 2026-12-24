//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import Grove
import Testing
@testable import Trove
import TroveSensorKit
import UIKit


extension CollectionRefreshRuntimeTests {
    @MainActor
    private final class PausedNotificationDelegate: TroveAppDelegate {
        let dispatchEntered = AsyncStream<Void>.makeStream()
        let resumeDispatch = AsyncStream<Void>.makeStream()
        private var pauseNextDispatch = true

        override var configuration: Configuration {
            Configuration { collectionRefresh }
        }

        override func dispatchRemoteNotification(_ userInfo: [AnyHashable: Any]) async -> UIBackgroundFetchResult {
            if pauseNextDispatch {
                pauseNextDispatch = false
                dispatchEntered.continuation.yield(())
                for await _ in resumeDispatch.stream { break }
            }
            return await super.dispatchRemoteNotification(userInfo)
        }

        func deliver() throws -> AsyncStream<UIBackgroundFetchResult> {
            let completion = AsyncStream<UIBackgroundFetchResult>.makeStream()
            let delegate: any UIApplicationDelegate = self
            let delivered: Void? = delegate.application?(UIApplication.shared, didReceiveRemoteNotification: Fixture.wake) { result in
                completion.continuation.yield(result)
                completion.continuation.finish()
            }
            try #require(delivered != nil)
            return completion.stream
        }
    }

    @Test(arguments: [false, true])
    func delegateRejectsStaleReceiptsBeforeGroveDispatch(switchAccounts: Bool) async throws {
        let fixture = try Fixture()
        let receivedAt = ContinuousClock.now
        fixture.wakeClock = receivedAt
        let runtime = fixture.runtime()
        let delegate = PausedNotificationDelegate()
        delegate.collectionRefresh = runtime
        runtime.start()
        runtime.receiveUpdatedDeviceToken(Fixture.device)
        await fixture.waitForOwner()

        let deferred = try delegate.deliver()
        for await _ in delegate.dispatchEntered.stream { break }
        if switchAccounts {
            fixture.session = try Fixture.snapshot()
            runtime.registrationOpportunity()
            await fixture.waitForOwner()
        } else {
            fixture.wakeClock = receivedAt.advanced(by: .seconds(21))
        }
        delegate.resumeDispatch.continuation.yield(())
        var oldResults = deferred.makeAsyncIterator()
        #expect(await oldResults.next() == .noData)
        #expect(await oldResults.next() == nil)
        #expect(fixture.readSessions.isEmpty)

        var newResults = try delegate.deliver().makeAsyncIterator()
        #expect(await newResults.next() == .newData)
        #expect(await newResults.next() == nil)
        #expect(fixture.readSessions == [try #require(fixture.session)])
        await runtime.stop()
    }

    @Test
    func sensorRuntimeAbandonsTheObservedSessionAfterAnInFlightStop() async throws {
        let fixture = try Fixture()
        let original = try #require(fixture.session)
        let replacement = try Fixture.snapshot()
        let model = HealthDataModel(transport: .init(session: { fixture.session }, run: { _, _ in .ready }))
        let blocked = AsyncStream<Void>.makeStream()
        let resume = AsyncStream<Void>.makeStream()
        let completed = AsyncStream<Void>.makeStream()
        var calls: [SensorKitCollectionSource] = []
        let runtime = SensorDataRuntime(
            model: model,
            recording: .init(configured: { [.onWrist, .pedometer] }, stop: { sensor, checkSession in
                try checkSession()
                calls.append(sensor)
                if calls.count == 1 {
                    #expect(fixture.session == original)
                    blocked.continuation.yield(())
                    for await _ in resume.stream { break }
                }
                if sensor == .pedometer {
                    #expect(fixture.session == replacement)
                    completed.continuation.yield(())
                }
            }),
            scheduler: nil,
            isEnabled: { false }
        )
        runtime.start(notificationCenter: NotificationCenter())
        for await _ in blocked.stream { break }
        fixture.session = replacement
        resume.continuation.yield(())
        for await _ in completed.stream { break }
        await runtime.stop()
        #expect(calls == [.onWrist, .onWrist, .pedometer])
    }

    @Test
    func sensorRuntimeRechecksImmediatelyBeforeIssuingTheCommand() async throws {
        let fixture = try Fixture()
        let original = try #require(fixture.session)
        let replacement = try Fixture.snapshot()
        let model = HealthDataModel(transport: .init(session: { fixture.session }, run: { _, _ in .ready }))
        let prepared = AsyncStream<Void>.makeStream()
        let resume = AsyncStream<Void>.makeStream()
        let completed = AsyncStream<Void>.makeStream()
        var preparing: [KeycloakSessionSnapshot] = []
        var issued: [KeycloakSessionSnapshot] = []
        let runtime = SensorDataRuntime(
            model: model,
            recording: .init(configured: { [.onWrist] }, stop: { _, checkSession in
                let owner = try #require(fixture.session)
                preparing.append(owner)
                if owner == original {
                    prepared.continuation.yield(())
                    for await _ in resume.stream { break }
                }
                try checkSession()
                issued.append(owner)
                completed.continuation.yield(())
            }),
            scheduler: nil,
            isEnabled: { false }
        )
        runtime.start(notificationCenter: NotificationCenter())
        for await _ in prepared.stream { break }
        fixture.session = replacement
        resume.continuation.yield(())
        for await _ in completed.stream { break }
        await runtime.stop()
        #expect(preparing == [original, replacement])
        #expect(issued == [replacement])
    }
}
