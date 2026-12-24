//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import GroveFHIRContract
import Testing
@testable import TroveAPIClient


/// Opt-in workload that fills the largest record, Bundle and batch settings. The peak memory is an upper bound for the
/// client, because the process also builds the records and answers as the synthetic HTTP peer.
struct EventMaximaWorkloadTests {
    enum Shape: String {
        /// One record of the largest size.
        case record
        /// The largest number of records, which together fill the largest Bundle.
        case batch

        var recordCount: Int { self == .record ? 1 : EventSubmissionLimits.maximumBatchEvents }
        var recordBytes: Int { EventSubmissionLimits.maximumEventBytes / recordCount }
    }

    private static let shape = ProcessInfo.processInfo.environment["TROVE_TEST_EVENT_MAXIMUM"].flatMap(Shape.init)
    private static let now = Date(timeIntervalSince1970: 1_800_000_000)
    private static let settings = [
        "COLLECTION_MAX_RECORD_BYTES": String(EventSubmissionLimits.maximumEventBytes),
        "COLLECTION_MAX_BUNDLE_BYTES": String(EventSubmissionLimits.maximumBundleBytes),
        "COLLECTION_MAX_ENVELOPE_BYTES": String(EventSubmissionLimits.maximumEnvelopeBytes),
        "COLLECTION_MAX_BATCH_RECORDS": String(EventSubmissionLimits.maximumBatchEvents)
    ]

    /// A record of exactly the requested size. Each note stays below the graph decoder's 1 MiB string limit.
    private static func record(_ ordinal: Int, byteCount: Int) throws -> ExchangeRecord {
        let noteCount = byteCount / (1024 * 1024) + 1
        func make(_ notes: [String]) throws -> ExchangeRecord {
            try RecordFixture.make(
                sourceID: DeliveryFixture.sourceID,
                registrationID: DeliveryFixture.epoch,
                seed: "maximum-\(ordinal)",
                notes: notes,
                sourceSeed: "maximum-\(ordinal)"
            )
        }
        let missing = try byteCount - make(Array(repeating: "x", count: noteCount)).json.count
        return try make((0..<noteCount).map { note in
            String(repeating: "x", count: 1 + missing / noteCount + (note < missing % noteCount ? 1 : 0))
        })
    }

    private static func measured(_ operation: () async throws -> Void) async throws -> Double {
        let started = ProcessInfo.processInfo.systemUptime
        try await operation()
        return ProcessInfo.processInfo.systemUptime - started
    }

    private static func stage(_ shape: Shape, in journal: EventDeliveryJournal) async throws {
        for ordinal in 0..<shape.recordCount {
            let record = try Self.record(ordinal, byteCount: shape.recordBytes)
            try #require(record.json.count == shape.recordBytes)
            let checkpoint = try await journal.checkpoint(for: DeliveryFixture.sourceID)
            _ = try await journal.stage(from: checkpoint, nextCursor: Data("maximum-\(ordinal)".utf8), payloads: [
                .init(bytes: record.json, targets: [.init(consentID: DeliveryFixture.consentID, outputFullURLs: record.outputFullURLs)])
            ])
        }
    }

    private static func report(_ shape: Shape, seconds: [String: Double], stats: BacklogDeliveryTransport.Snapshot) throws {
        var values: [String: Any] = [
            "recordBytes": shape.recordBytes,
            "recordCount": shape.recordCount,
            "bundleBytes": stats.maximumBundleBytes,
            "envelopeBytes": stats.maximumEnvelopeBytes,
            "peakResidentBytes": try CollectionBacklogWorkloadTests.peakResidentBytes(),
            "boundary": "synthetic HTTP peer; real generated client, journal and drainer; peak memory includes the peer and the fixture"
        ]
        for (step, value) in seconds { values["\(step)Seconds"] = value }
        let bytes = try JSONSerialization.data(withJSONObject: values, options: [.sortedKeys])
        print("TROVE_EVENT_MAXIMUM_WORKLOAD " + String(decoding: bytes, as: UTF8.self))
    }

    @Test(.enabled(if: EventMaximaWorkloadTests.shape != nil))
    func oneRequestAtTheLargestSettingsDeliversEveryRecord() async throws {
        let shape = try #require(Self.shape)
        let capacity = try EventDeliveryCapacityConfiguration(settings: Self.settings)
        try await DeliveryFixture.withJournal(limits: capacity.journal) { journal, _ in
            let stageSeconds = try await Self.measured { try await Self.stage(shape, in: journal) }
            let transport = BacklogDeliveryTransport()
            let client = Client(
                serverURL: try #require(URL(string: DeliveryFixture.scope.backend)), configuration: .trove, transport: transport
            )
            func drain(at instant: Date) async throws -> [EventDeliveryJournal.DeliveryStatus] {
                try await EventDeliveryDrainer(
                    journal: journal,
                    scope: DeliveryFixture.scope,
                    client: client,
                    fence: .init(),
                    limits: capacity.admission,
                    validateSession: {},
                    now: { instant }
                ).drain(limit: shape.recordCount).map(\.status)
            }
            // The peer accepts the first request and loses its reply. The second drain asks for the receipts.
            let submitSeconds = try await Self.measured { _ = try await drain(at: Self.now) }
            let recoverySeconds = try await Self.measured {
                let statuses = try await drain(at: Self.now.addingTimeInterval(600))
                #expect(statuses == Array(repeating: .delivered, count: shape.recordCount))
            }
            let stats = await transport.snapshot()
            #expect(stats.maximumBatchRecords == shape.recordCount)
            #expect(stats.submittedRecords == shape.recordCount && stats.duplicateSubmissions == 0)
            #expect(stats.lookupRequests == shape.recordCount)
            try Self.report(shape, seconds: ["stage": stageSeconds, "submit": submitSeconds, "recovery": recoverySeconds], stats: stats)
        }
    }
}
