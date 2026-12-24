// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

#if canImport(HealthKit)

import Foundation
import GroveHealthKit
import GroveHealthKitFHIR
import HealthKit


/// The beats of one series, read from HealthKit only when the recording writer requests the next one.
private struct HeartbeatSequence: AsyncSequence, Sendable {
    struct AsyncIterator: AsyncIteratorProtocol {
        var beats: HKHeartbeatSeriesQueryDescriptor.Results.AsyncIterator

        mutating func next() async throws -> HealthKitFHIRExporter.Record.Heartbeat? {
            try await beats.next().map { .init(timeSinceSeriesStart: $0.timeIntervalSinceStart, precededByGap: $0.precededByGap) }
        }
    }

    let series: HKHeartbeatSeriesSample
    let healthStore: HKHealthStore

    func makeAsyncIterator() -> AsyncIterator {
        AsyncIterator(beats: HKHeartbeatSeriesQueryDescriptor(series).results(for: healthStore).makeAsyncIterator())
    }
}


extension HealthKitAcquisition {
    /// One complete series per page. Grove pulls the SDK sequence into a bounded immutable file;
    /// no beat array or CSV buffer accumulates in the client. Consent is checked before invoking the reader.
    static func queryHeartbeats(
        _ healthKit: GroveHealthKit.HealthKit, anchor: inout QueryAnchor, predicate: NSPredicate, maximumRecordingBytes: Int
    ) async throws -> Delta {
        let changes = try await healthKit.query(.heartbeatSeries, timeRange: .ever, anchor: &anchor, limit: 1, predicate: predicate)
        return Delta(
            added: changes.added,
            deletedIDs: changes.deleted.map(\.uuid),
            nextAnchor: anchor,
            readHeartbeatSeries: { series in
                try await HealthKitRecordingFile.heartbeatSeries(
                    series,
                    beats: HeartbeatSequence(series: series, healthStore: healthKit.healthStore),
                    relativePath: "recordings/\(series.uuid.uuidString.lowercased()).csv",
                    maximumByteCount: maximumRecordingBytes
                )
            }
        )
    }
}

#endif
