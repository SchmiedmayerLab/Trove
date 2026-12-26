//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Testing
@testable import Trove
import TroveAPIClient
import TroveSensorKit


extension CollectionRefreshRuntimeTests {
    private enum StepFailure: Error { case discovery, adapter }

    /// The queued records of every study are uploaded although the plan refresh and one data source failed.
    @Test
    func failedCollectionStepsDoNotSkipTheUpload() async throws {
        let fixture = try Fixture()
        let owner = try #require(fixture.session)
        var ran: [String] = []
        try await withPreparedJournal(for: owner, prepare: { journal in
            let steps = CollectionSteps(isolating: true) {}
            await #expect(throws: StepFailure.discovery) {
                _ = try await steps.collect(in: journal, uploading: true) {
                    try await HealthDataSession.runCollectionAdapters(
                        .sync,
                        journal: journal,
                        recording: .init(configured: { [] }, stop: { _, _ in }),
                        authority: .init(
                            scope: journal.scope,
                            checkSession: {},
                            discover: { try await steps.run { throw StepFailure.discovery } ?? false },
                            makeClient: { throw StepFailure.adapter }
                        ),
                        adapters: { _ in
                            for source in ["first", "second"] {
                                try await steps.run {
                                    ran.append(source)
                                    if source == "first" { throw StepFailure.adapter }
                                }
                            }
                            return []
                        }
                    )
                } upload: {
                    ran.append("upload")
                }
            }
        }) { _, _ in }
        #expect(ran == ["first", "second", "upload"])
    }

    @Test(arguments: [false, true])
    func cancellationAndAClosedSessionEndThePass(sessionClosed: Bool) async throws {
        let fixture = try Fixture()
        let owner = try #require(fixture.session)
        var ran: [String] = []
        try await withPreparedJournal(for: owner, prepare: { journal in
            let steps = CollectionSteps(isolating: true) {
                if sessionClosed { throw CancellationError() }
            }
            await #expect(throws: CancellationError.self) {
                _ = try await steps.collect(in: journal, uploading: true) {
                    try await steps.run {
                        if sessionClosed { throw StepFailure.adapter }
                        throw CancellationError()
                    }
                } upload: {
                    ran.append("upload")
                }
            }
        }) { _, _ in }
        #expect(ran.isEmpty)
    }

    /// Only the sensor with the oversized record stops, and the participant sees that its data is not sent.
    @Test
    func anOversizedSensorRecordStopsOnlyItsSensor() async throws {
        let fixture = try Fixture()
        let owner = try #require(fixture.session)
        var read: [SensorKitCollectionSource] = []
        var status: HealthDataStatus?
        try await withPreparedJournal(for: owner, prepare: { journal in
            let steps = CollectionSteps(isolating: true) {}
            do {
                _ = try await steps.collect(in: journal, uploading: false) {
                    try await SensorDataSession.readEach([.onWrist, .pedometer], steps: steps) { source in
                        read.append(source)
                        if source == .onWrist { throw EventDeliveryJournal.JournalError.recordTooLarge }
                        return true
                    }
                } upload: {}
            } catch {
                status = HealthDataStatus(error: error)
            }
        }) { _, _ in }
        #expect(read == [.onWrist, .pedometer])
        #expect(status == .sensorRecordTooLarge)
    }

    /// Setup and permission requests report a failure at once.
    @Test
    func anActionThatDoesNotIsolateStepsEndsAtTheFirstFailure() async throws {
        let steps = CollectionSteps(isolating: false) {}
        await #expect(throws: StepFailure.adapter) { try await steps.run { throw StepFailure.adapter } }
    }
}
