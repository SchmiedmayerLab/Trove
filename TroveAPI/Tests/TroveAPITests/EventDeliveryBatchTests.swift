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
import TroveAPIClient


struct EventDeliveryBatchTests {
    private static let start = Date(timeIntervalSince1970: 1_800_000_000)

    @Test
    func configuredRecordCountSplitsBundlesWithoutDroppingRecords() async throws {
        try await DeliveryFixture.withJournal { journal, _ in
            let ids = try await Self.stage(journal, count: 5)
            let transport = DeliveryTransport()
            let limits = try EventSubmissionLimits.Configuration(
                recordBytes: 4 * 1024 * 1024,
                bundleBytes: 4 * 1024 * 1024 + 1024,
                envelopeBytes: 6 * 1024 * 1024,
                packedRecords: 2
            )
            let drainer = try EventDeliveryDrainer(
                journal: journal,
                scope: DeliveryFixture.scope,
                client: Client(serverURL: #require(URL(string: DeliveryFixture.scope.backend)), configuration: .trove, transport: transport),
                fence: .init(),
                limits: limits,
                validateSession: {}
            )
            #expect(try await drainer.drain().map(\.deliveryID) == ids)
            #expect(await transport.submittedBatches.map { $0.events.count } == [2, 2, 1])
        }
    }

    @Test
    func standardPackedBudgetExceedsIndependentEventBatchLimit() async throws {
        try await DeliveryFixture.withJournal { journal, _ in
            var ids = try await Self.stage(journal, count: 128)
            ids += try await Self.stage(journal, count: 1)
            let transport = DeliveryTransport()
            let results = try await Self.drainer(journal, transport: transport).drain()
            #expect(results.map(\.deliveryID) == ids)
            #expect(results.map(\.status) == Array(repeating: .delivered, count: 129))
            #expect(await transport.submittedBatches.map { $0.events.count } == [129])
            #expect(await transport.paths.count == 1)
        }
    }

    @Test
    func sharedNodesTravelOnceAndOriginalRecordBytesRemainRecoverable() async throws {
        try await DeliveryFixture.withJournal { journal, _ in
            let ids = try await Self.stage(journal, count: 2)
            let transport = DeliveryTransport()
            #expect(try await Self.drainer(journal, transport: transport).drain().map(\.status) == [.delivered, .delivered])
            let bundles = await transport.submittedBundleBytes
            #expect(await transport.compressedBatches == [true])
            try #require(bundles.count == 1)
            let graph = try ExchangeGraph(validating: bundles[0], kind: .active)
            #expect(try graph.records().count == 2)
            #expect(graph.bundle.entry?.count == 6) // Two outputs, two Provenances, two shared Devices.
            let originals = await transport.submittedBytes
            for (id, bytes) in zip(ids, originals) {
                let receipt = try #require(await journal.receipt(for: id))
                let commitment = try EventSubmissionCommitment(
                    sourceID: DeliveryFixture.sourceID,
                    originalBytes: bytes,
                    targets: [.init(consentID: DeliveryFixture.consentID, outputFullURLs: ["urn:output:a"])]
                )
                try commitment.verify(receipt)
            }
        }
    }

    @Test(arguments: [(DeliveryTransport.Behavior.loseFirstResponse, [0, 1, 2]), (.partialLoss(2), [0, 1, 2, 2])])
    func lostReplyRecoversEachMemberAfterReopening(behavior: DeliveryTransport.Behavior, expectedPayloadIndices: [Int]) async throws {
        try await DeliveryFixture.withJournal { journal, url in
            let ids = try await Self.stage(journal, count: 3)
            let transport = DeliveryTransport()
            await transport.configure(behavior)
            let results = try await Self.drainer(journal, transport: transport).drain()
            #expect(results.allSatisfy(Self.waiting))
            for id in ids { #expect(try await journal.receipt(for: id) == nil) }
            let originals = await transport.submittedBytes
            await journal.close()
            let reopened = try EventDeliveryJournal(url: url, scope: DeliveryFixture.scope, mode: .openExisting)
            let recovery = try Self.drainer(reopened, transport: transport, at: Self.start.addingTimeInterval(600))
            #expect(try await recovery.drain().map(\.status) == [.delivered, .delivered, .delivered])
            #expect(await transport.paths.filter { $0.hasSuffix("/event-receipts/lookup") }.count == 3)
            let submitted = await transport.submittedBytes
            #expect(submitted == expectedPayloadIndices.map { originals[$0] })
            for id in ids { #expect(try await reopened.receipt(for: id) != nil) }
            await reopened.close()
        }
    }

    @Test
    func revisionsOfOneMeasurementTravelSeparatelyWithoutLosingEitherVersion() async throws {
        try await DeliveryFixture.withJournal { journal, _ in
            let checkpoint = try await journal.checkpoint(for: DeliveryFixture.sourceID)
            let records = try ["first", "revised"].map {
                try RecordFixture.make(sourceID: DeliveryFixture.sourceID, registrationID: checkpoint.epoch, seed: $0)
            }
            #expect(records[0].sourceRecord == records[1].sourceRecord)
            #expect(records[0].version != records[1].version)
            let ids = try await journal.stage(from: checkpoint, nextCursor: Data([2]), payloads: records.map {
                .init(bytes: $0.json, targets: [])
            })
            let transport = DeliveryTransport()
            let outcomes = try await Self.drainer(journal, transport: transport).drain()
            #expect(outcomes.map(\.deliveryID) == ids)
            #expect(outcomes.map(\.status) == [.delivered, .delivered])
            #expect(await transport.submittedBatches.map { $0.events.count } == [1, 1])
            #expect(await transport.submittedBytes == records.map(\.json))
        }
    }

    @Test(arguments: [-1, 1])
    func missingOrExtraResultsRetainAllMembers(delta: Int) async throws {
        try await DeliveryFixture.withJournal { journal, _ in
            let ids = try await Self.stage(journal, count: 2)
            let transport = DeliveryTransport()
            await transport.configure(.responseCountDelta(delta))
            let result = try await Self.drainer(journal, transport: transport).drain()
            #expect(result.allSatisfy(Self.waiting))
            #expect(try await journal.pendingDeliveryIDs() == ids)
            for id in ids { #expect(try await journal.receipt(for: id) == nil) }
            let recovered = try Self.drainer(journal, transport: transport, at: Self.start.addingTimeInterval(600))
            #expect(try await recovered.drain().map(\.status) == [.delivered, .delivered])
            #expect(await transport.submittedBatches.count == 1)
        }
    }

    @Test(arguments: [200, 399, 600])
    func invalidProblemStatusDefersOnlyThatMember(code: Int) async throws {
        try await DeliveryFixture.withJournal { journal, _ in
            let ids = try await Self.stage(journal, count: 3)
            let transport = DeliveryTransport()
            await transport.configure(.problemStatus(code))
            let result = try await Self.drainer(journal, transport: transport).drain()
            try #require(result.map(\.deliveryID) == ids)
            #expect(result[0].status == .delivered)
            #expect(result[1].status == .removed)
            #expect(Self.waiting(result[2]))
            #expect(try await journal.pendingDeliveryIDs() == [ids[2]])
            #expect(try await journal.receipt(for: ids[0]) != nil)
            #expect(try await journal.receipt(for: ids[2]) == nil)
        }
    }

    @Test(arguments: [false, true])
    func unauthorizedMemberStopsBeforeCommittingSiblingReceipts(invalidSibling: Bool) async throws {
        try await DeliveryFixture.withJournal { journal, _ in
            let ids = try await Self.stage(journal, count: 2)
            let transport = DeliveryTransport()
            await transport.configure(invalidSibling ? .invalidAndUnauthorized : .problemStatus(401))
            let drainer = try Self.drainer(journal, transport: transport)
            await #expect(throws: EventDeliveryDrainer.DeliveryError.authenticationRequired) { try await drainer.drain() }
            for id in ids { #expect(try await journal.receipt(for: id) == nil) }
            await #expect(throws: EventDeliveryDrainer.DeliveryError.authenticationRequired) { try await drainer.drain() }
            #expect(await transport.paths.count == 1)
        }
    }

    @Test
    func oneInvalidReceiptCannotDiscardAValidSibling() async throws {
        try await DeliveryFixture.withJournal { journal, _ in
            let ids = try await Self.stage(journal, count: 2)
            let transport = DeliveryTransport()
            await transport.configure(.mismatchFirst)
            let result = try await Self.drainer(journal, transport: transport).drain()
            #expect(result.map(\.status) == [.blocked(.invalidReceipt), .delivered])
            #expect(try await journal.pendingDeliveryIDs() == [ids[0]])
            #expect(try await journal.receipt(for: ids[0]) == nil)
            #expect(try await journal.receipt(for: ids[1]) != nil)
        }
    }

    @Test
    func reorderedReceiptsAreNotAssignedToDifferentEvents() async throws {
        try await DeliveryFixture.withJournal { journal, _ in
            let ids = try await Self.stage(journal, count: 2)
            let transport = DeliveryTransport()
            await transport.configure(.reverseResults)
            let result = try await Self.drainer(journal, transport: transport).drain()
            #expect(result.map(\.status) == [.blocked(.invalidReceipt), .blocked(.invalidReceipt)])
            #expect(try await journal.pendingDeliveryIDs() == ids)
        }
    }

    @Test
    func changingSourcesFlushesTheEnvelopeWithoutChangingQueueOrder() async throws {
        try await DeliveryFixture.withJournal { journal, _ in
            var ids = try await Self.stage(journal, count: 1)
            let other = UUID()
            try await DeliveryFixture.register(journal, sourceID: other, query: Data([2]))
            ids += try await Self.stage(journal, count: 1, sourceID: other)
            ids += try await Self.stage(journal, count: 1)
            let transport = DeliveryTransport()
            let result = try await Self.drainer(journal, transport: transport).drain()
            #expect(result.map(\.deliveryID) == ids)
            #expect(result.map(\.status) == [.delivered, .delivered, .delivered])
            #expect(await transport.batchSourceIDs == [DeliveryFixture.sourceID, other, DeliveryFixture.sourceID])
        }
    }

    @Test(arguments: [2_500_000, 4 * 1024 * 1024])
    func payloadBoundSplitsRequestsAndPreservesMaximumSizedEvents(size: Int) async throws {
        try await DeliveryFixture.withJournal { journal, _ in
            _ = try await Self.stage(journal, count: 2, byteCount: size)
            let transport = DeliveryTransport()
            #expect(try await Self.drainer(journal, transport: transport).drain().map(\.status) == [.delivered, .delivered])
            #expect(await transport.submittedBatches.map { $0.events.count } == [1, 1])
            #expect(await transport.submittedBytes.map(\.count) == [size, size])
            #expect(await transport.batchBodyBytes.allSatisfy { $0 <= 6 * 1024 * 1024 })
        }
    }

    @Test
    func completeSuccessReceiptsConstrainLargerConfiguredPackedBatches() async throws {
        try await DeliveryFixture.withJournal { journal, _ in
            var ids: [UUID] = []
            for _ in 0..<4 { ids += try await Self.stage(journal, count: 128) }
            let transport = DeliveryTransport()
            let limits = try EventSubmissionLimits.Configuration(
                recordBytes: EventSubmissionLimits.maximumEventBytes,
                bundleBytes: EventSubmissionLimits.maximumBundleBytes,
                envelopeBytes: EventSubmissionLimits.maximumEnvelopeBytes,
                packedRecords: 512
            )
            let drainer = try EventDeliveryDrainer(
                journal: journal,
                scope: DeliveryFixture.scope,
                client: Client(
                    serverURL: #require(URL(string: DeliveryFixture.scope.backend)),
                    configuration: .trove,
                    transport: transport,
                    middlewares: [EventBatchResponseLimit()]
                ),
                fence: .init(),
                limits: limits,
                validateSession: {}
            )
            let outcomes = try await drainer.drain()
            #expect(outcomes.map(\.deliveryID) == ids)
            #expect(outcomes.allSatisfy { $0.status == .delivered })
            let batches = await transport.submittedBatches
            let sizes = await transport.batchResponseBytes
            #expect(batches.count > 1)
            #expect(batches.map { $0.events.count }.reduce(0, +) == ids.count)
            #expect(sizes.count == batches.count)
            #expect(sizes.allSatisfy { (1...256 * 1024).contains($0) })
            print("Synthetic packed success receipt arrays (bytes): \(sizes)")
            #expect(await transport.paths.allSatisfy { $0.hasSuffix("/record-bundles") })
        }
    }

    @Test
    func intentBytesAlsoBoundTheEnvelope() async throws {
        try await DeliveryFixture.withJournal { journal, _ in
            let outputs = (0..<480).map { "urn:output:\($0):" + String(repeating: "a", count: 480) }
            let targets = [DeliveryFixture.consentID, UUID()].map { EventTargetIntent.Target(consentID: $0, outputFullURLs: outputs) }
            _ = try await Self.stage(journal, count: 16, targets: targets)
            let transport = DeliveryTransport()
            let result = try await Self.drainer(journal, transport: transport).drain()
            #expect(result.map(\.status) == Array(repeating: .delivered, count: 16))
            let batches = await transport.submittedBatches
            #expect(batches.count == 2)
            #expect(batches.flatMap(\.events).count == 16)
            #expect(await transport.batchBodyBytes.allSatisfy { $0 <= 6 * 1024 * 1024 })
        }
    }
}


extension EventDeliveryBatchTests {
    private static func stage(
        _ journal: EventDeliveryJournal,
        count: Int,
        sourceID: UUID = DeliveryFixture.sourceID,
        byteCount: Int? = nil,
        targets: [EventTargetIntent.Target] = [.init(consentID: DeliveryFixture.consentID, outputFullURLs: ["urn:output:a"])]
    ) async throws -> [UUID] {
        let checkpoint = try await journal.checkpoint(for: sourceID)
        let producer = UUID()
        let payloads = try (0..<count).map { index -> EventDeliveryJournal.Payload in
            let seed = "\(producer):\(index)"
            let record = try RecordFixture.make(sourceID: sourceID, registrationID: checkpoint.epoch, seed: seed, note: "x", sourceSeed: seed)
            let bytes: Data
            if let byteCount {
                try #require(byteCount >= record.json.count)
                bytes = try RecordFixture.make(
                    sourceID: sourceID,
                    registrationID: checkpoint.epoch,
                    seed: seed,
                    note: String(repeating: "x", count: byteCount - record.json.count + 1),
                    sourceSeed: seed
                ).json
                try #require(bytes.count == byteCount)
            } else {
                bytes = record.json
            }
            return .init(bytes: bytes, targets: targets)
        }
        return try await journal.stage(from: checkpoint, nextCursor: Data(UUID().uuidString.utf8), payloads: payloads)
    }

    private static func waiting(_ result: EventDeliveryDrainer.Outcome) -> Bool {
        if case .waiting = result.status { true } else { false }
    }

    private static func drainer(
        _ journal: EventDeliveryJournal, transport: DeliveryTransport, at date: Date = Self.start
    ) throws -> EventDeliveryDrainer {
        try .init(
            journal: journal,
            scope: DeliveryFixture.scope,
            client: Client(serverURL: #require(URL(string: DeliveryFixture.scope.backend)), configuration: .trove, transport: transport),
            fence: .init(),
            validateSession: {},
            now: { date }
        )
    }
}
