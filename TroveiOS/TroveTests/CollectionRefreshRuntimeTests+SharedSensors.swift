//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import GroveSensorKit
import Testing
@testable import Trove
import TroveAPIClient
import TroveSensorKit


extension CollectionRefreshRuntimeTests {
    @Test
    func sharedSensorsStartOnceAndStopOnlyAfterTheLastWithdrawal() async throws {
        let fixture = try Fixture()
        try fixture.finishSignIn(as: Fixture.snapshot(), retained: false)
        let owner = try #require(fixture.session)
        let shared = ["SRSensor.onWristState", "SRSensor.pedometerData"]
        let first = try sensorPlan(for: shared + ["SRSensor.visits"])
        let second = try sensorPlan(for: shared + ["SRSensor.messagesUsageReport"])
        try #require(first.studyId != second.studyId && first.enrollmentId != second.enrollmentId)
        try await withPreparedJournal(for: owner, prepare: { journal in
            try await retain([first, second], in: journal)
            try await bindInstall(.sensorkit, in: journal)
            let api = TroveAPIModule(sessionLifecycle: fixture.lifecycle)
            try await checkRecordingLifecycle(api: api, journal: journal, first: first.enrollmentId, second: second.enrollmentId)
        }) { scope, url in
            let journal = try EventDeliveryJournal(url: url, scope: scope, mode: .openExisting)
            let state = try await journal.collectionState()
            await journal.close()
            #expect(Set(state.collections.map(\.id)) == [first.enrollmentId, second.enrollmentId])
            let running = state.collections.filter { !$0.isStopped }
            #expect(running.isEmpty)
            #expect(state.snapshot?.permitsSensorKitAcquisition != true)
        }
    }

    private func checkRecordingLifecycle(api: TroveAPIModule, journal: EventDeliveryJournal, first: String, second: String) async throws {
        let owner = try #require(api.sessionSnapshot)
        let expected: Set<SensorKitCollectionSource> = [.onWrist, .pedometer, .visits, .messagesUsage]
        var started: [SensorKitCollectionSource] = []
        var stopped: [SensorKitCollectionSource] = []
        let recording = SensorDataConfiguration.Recording(
            configured: { [.onWrist, .pedometer, .visits, .messagesUsage, .phoneUsage] },
            stop: { source, check in
                try check()
                stopped.append(source)
            }
        )
        let session = SensorDataSession(
            api: api,
            sensorKit: GroveSensorKit.SensorKit(),
            session: owner,
            steps: CollectionSteps(isolating: false) {},
            includesRecentlyRead: false,
            recording: recording,
            requestAccess: { _, sources in sources.count == expected.count && Set(sources) == expected },
            startRecording: { started.append($0) }
        )
        let model = HealthDataModel(transport: .init(
            session: { api.sessionSnapshot },
            run: { action, _ in
                let status = try await session.perform(action, journal: journal)
                return try #require(status)
            },
            stopCollection: { enrollment, _ in
                let identifier = try #require(UUID(uuidString: enrollment))
                return try await journal.stopCollection(for: identifier).snapshot
            },
            recording: recording
        ))
        await model.run(.requestAccess)
        try #require(model.status == .permissionRequested)
        #expect(started.count == expected.count && Set(started) == expected)
        #expect(Set(stopped).isSubset(of: [.phoneUsage]))
        stopped.removeAll()
        try await model.stopCollection(enrollmentId: first, for: owner)
        let firstStops = stopped.filter { $0 != .phoneUsage }
        #expect(firstStops == [.visits])
        stopped.removeAll()
        try await model.stopCollection(enrollmentId: second, for: owner)
        let lastStops = stopped.filter { $0 != .visits && $0 != .phoneUsage }
        #expect(lastStops.count == 3 && Set(lastStops) == [.onWrist, .pedometer, .messagesUsage])
        #expect(started.count == expected.count)
    }
}
