//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import SQLite3
import Testing
@testable import Trove
import TroveAPIClient
import TroveSensorKit


extension CollectionRefreshRuntimeTests {
    enum StartupFailure: Sendable { case open, decode, acknowledgement }

    @Test(arguments: [StartupFailure.open, .decode, .acknowledgement])
    func startupStopsAllReadersOnlyWhenJournalAuthorityCannotBeRead(failure: StartupFailure) async throws {
        let fixture = try Fixture()
        let owner = try #require(fixture.session)
        let allowed = try sensorPlan(for: ["SRSensor.onWristState"])
        try await withPreparedJournal(for: owner, prepare: { journal in
            try await retain([allowed], in: journal)
        }) { scope, url in
            switch failure {
            case .open: try Data([0x42]).write(to: url)
            case .decode: try corruptCollectionState(at: url)
            case .acknowledgement: break
            }
            try await assertStartupStops(failure, fixture: fixture, scope: scope, url: url)
        }
    }

    private func assertStartupStops(
        _ failure: StartupFailure, fixture: Fixture, scope: EventDeliveryJournal.Scope, url: URL
    ) async throws {
        let observed = AsyncStream<Void>.makeStream()
        let transport = HealthDataModel.Transport(
            session: { fixture.session },
            run: { _, _ in Issue.record("Unexpected foreground run"); return .ready },
            openRecordingJournal: { expected in
                try #require(expected == scope)
                return try EventDeliveryJournal(url: url, scope: expected, mode: .openExisting)
            }
        )
        var calls: [SensorKitCollectionSource] = []
        let runtime = SensorDataRuntime(
            model: .init(transport: transport),
            recording: .init(configured: { [.pedometer, .onWrist] }, stop: { sensor, checkSession in
                try checkSession()
                calls.append(sensor)
                if sensor == .pedometer { throw RegistrationFailure.transport }
            }),
            scheduler: nil,
            isEnabled: { true }
        )
        runtime.start(notificationCenter: NotificationCenter(), isForeground: {
            observed.continuation.yield(())
            return false
        })
        for await _ in observed.stream { break }
        await runtime.stop()

        #expect(calls == (failure == .acknowledgement ? [.pedometer] : [.pedometer, .onWrist]))
    }

    @Test
    func startupReadFailureCannotStopReadersAfterAccountSwitch() async throws {
        let fixture = try Fixture()
        let original = try #require(fixture.session)
        let replacement = try Fixture.snapshot()
        let allowed = try sensorPlan(for: ["SRSensor.onWristState", "SRSensor.pedometerData"])
        try await withPreparedJournal(for: replacement, prepare: { journal in
            try await retain([allowed], in: journal)
        }) { scope, url in
            let begun = AsyncStream<Void>.makeStream()
            let resume = AsyncStream<Void>.makeStream()
            let observed = AsyncStream<Void>.makeStream()
            let transport = HealthDataModel.Transport(
                session: { fixture.session },
                run: { _, _ in Issue.record("Unexpected foreground run"); return .ready },
                openRecordingJournal: { expected in
                    if expected.subject == original.subject {
                        begun.continuation.yield(())
                        for await _ in resume.stream { break }
                        throw EventDeliveryJournal.JournalError.corruptJournal
                    }
                    try #require(expected == scope)
                    return try EventDeliveryJournal(url: url, scope: expected, mode: .openExisting)
                }
            )
            let runtime = SensorDataRuntime(
                model: .init(transport: transport),
                recording: .init(configured: { [.onWrist, .pedometer] }, stop: { _, _ in
                    Issue.record("Stale scope must not issue a stop and the replacement permits both readers")
                }),
                scheduler: nil,
                isEnabled: { true }
            )
            runtime.start(notificationCenter: NotificationCenter(), isForeground: {
                observed.continuation.yield(())
                return false
            })
            for await _ in begun.stream { break }
            fixture.session = replacement
            resume.continuation.yield(())
            for await _ in observed.stream { break }
            await runtime.stop()
        }
    }

    private func corruptCollectionState(at url: URL) throws {
        var database: OpaquePointer?
        let opened = sqlite3_open_v2(url.path, &database, SQLITE_OPEN_READWRITE, nil)
        defer { sqlite3_close(database) }
        try #require(opened == SQLITE_OK)
        let updated = sqlite3_exec(database, "UPDATE collection_state SET content = x'00'", nil, nil, nil)
        try #require(updated == SQLITE_OK && sqlite3_changes(database) == 1)
    }
}
