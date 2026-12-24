//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import Testing
@testable import TroveAPIClient


extension EventDeliveryDrainerTests {
    @Test
    func malformedWireMembersKeepValidReceiptAndClosureSiblings() async throws {
        try await DeliveryFixture.withJournal { journal, _ in
            var ids: [UUID] = []
            for index in 0..<5 {
                ids += try await DeliveryFixture.stage(journal, changes: ["malformed:\(index)"])
            }
            let transport = DeliveryTransport()
            await transport.configure(.malformedBatchMembers)
            let statuses = try await Self.drainer(journal, transport: transport).drain().map(\.status)
            try #require(statuses.count == ids.count)
            #expect(statuses.first == .delivered)
            #expect(statuses.last == .removed)
            #expect(statuses[1...3].allSatisfy { if case .waiting = $0 { true } else { false } })
            #expect(try await journal.receipt(for: ids[0]) != nil)
            #expect(try await journal.pendingDeliveryIDs() == Array(ids[1...3]))
            #expect(await transport.submittedBatches.map { $0.events.count } == [5])
        }
    }

    @Test
    func deferredMemberWaitsForItsOwnRetryTime() async throws {
        try await DeliveryFixture.withJournal { journal, _ in
            _ = try await DeliveryFixture.stage(journal, changes: ["deferred"])
            let transport = DeliveryTransport()
            await transport.configure(.deferredMember(seconds: 120))
            let outcomes = try await Self.drainer(journal, transport: transport).drain()
            #expect(outcomes.map(\.status) == [.waiting(until: Self.start.addingTimeInterval(120))])
        }
    }

    @Test
    func unavailableMemberIsDeferredAndDeliveredUnchangedLater() async throws {
        try await DeliveryFixture.withJournal { journal, _ in
            var ids: [UUID] = []
            for index in 0..<3 {
                ids += try await DeliveryFixture.stage(journal, changes: ["unavailable:\(index)"])
            }
            let transport = DeliveryTransport()
            await transport.configure(.problemStatus(503))
            let first = try await Self.drainer(journal, transport: transport).drain()
            try #require(first.map(\.deliveryID) == ids)
            #expect(first[0].status == .delivered)
            guard case .waiting(let deadline) = first[2].status else {
                Issue.record("A 503 for one member did not defer its delivery")
                return
            }
            #expect(try await journal.pendingDeliveryIDs() == [ids[2]])
            #expect(try await journal.receipt(for: ids[2]) == nil)

            await transport.configure(.accept)
            #expect(try await Self.drainer(journal, transport: transport).drain().isEmpty)
            let later = try Self.drainer(journal, transport: transport, at: deadline.addingTimeInterval(1))
            #expect(try await later.drain().map(\.status) == [.delivered])
            #expect(try await journal.pendingDeliveryIDs().isEmpty)
            #expect(try await journal.receipt(for: ids[2]) != nil)
            let submitted = await transport.submittedBytes
            try #require(submitted.count == 4)
            #expect(submitted[3] == submitted[2])
        }
    }

    @Test
    func oversizedBatchResponsePreservesTheRecordForRetry() async throws {
        try await DeliveryFixture.withJournal { journal, _ in
            let id = try #require(await DeliveryFixture.stage(journal, changes: ["oversized-response"]).first)
            let transport = DeliveryTransport()
            await transport.configure(.oversizedBatchResponse)
            let result = try #require(await Self.drainer(journal, transport: transport).drain().first)
            guard case .waiting = result.status else {
                Issue.record("Oversized response did not defer the original record")
                return
            }
            #expect(try await journal.pendingDeliveryIDs() == [id])
            #expect(try await journal.receipt(for: id) == nil)
        }
    }

    @Test
    func journalKeepsRecordingUntilSubmittedBytesAndInstallationMatch() async throws {
        try await DeliveryFixture.withJournal { journal, _ in
            let (payload, _) = try RecordingDeliveryFixture.make()
            let checkpoint = try await journal.checkpoint(for: DeliveryFixture.sourceID)
            let id = try #require(await journal.stage(from: checkpoint, nextCursor: Data([1]), payloads: [payload]).first)
            let stored = try #require(await journal.prepareAttempt(id, at: Self.start))
            let file = try #require(stored.recordings.first)
            let fileURL = try await journal.recordingURL(for: file.id)
            let original = try Data(contentsOf: fileURL)
            let stale = EventDeliveryJournal.Attempt(
                deliveryID: id,
                bytes: Data(),
                commitment: stored.commitment,
                custodyWasUncertain: false,
                attemptCount: stored.attemptCount,
                recordings: stored.recordings
            )
            let fence = JournalSessionFence()
            let proof = Components.Schemas.ProblemDetails(
                title: "Closed", status: 410, eventClosure: stored.commitment.closureBinding(installationID: DeliveryFixture.epoch)
            )
            #expect(try await !journal.recordCollectionClosure(proof, for: stale, installationID: DeliveryFixture.epoch, fence: fence))
            let otherInstallation = UUID()
            var otherProof = proof
            otherProof.eventClosure = stored.commitment.closureBinding(installationID: otherInstallation)
            #expect(try await !journal.recordCollectionClosure(otherProof, for: stored, installationID: otherInstallation, fence: fence))
            #expect(try await journal.pendingDeliveryIDs() == [id])
            #expect(try await journal.reclaimRecordingFiles() == 0)
            #expect(try Data(contentsOf: fileURL) == original)

            #expect(try await journal.recordCollectionClosure(proof, for: stored, installationID: DeliveryFixture.epoch, fence: fence))
            #expect(try await journal.pendingDeliveryIDs().isEmpty)
            #expect(try await journal.reclaimRecordingFiles() == 1)
        }
    }

    @Test
    func bareReceiptLookupGoneLeavesUncertainBytesForRecovery() async throws {
        try await DeliveryFixture.withJournal { journal, _ in
            let id = try #require(await DeliveryFixture.stage(journal, changes: ["uncertain-closure"]).first)
            let transport = DeliveryTransport()
            await transport.configure(.loseFirstResponse)
            _ = try await Self.drainer(journal, transport: transport).drain()

            await transport.configure(.lookupGone)
            let outcomes = try await Self.drainer(journal, transport: transport, at: Self.start.addingTimeInterval(600)).drain()
            guard case .waiting(let deadline) = try #require(outcomes.first).status else {
                Issue.record("A receipt lookup 410 did not preserve uncertainty")
                return
            }
            #expect(try await journal.pendingDeliveryIDs() == [id])
            #expect(try await journal.receipt(for: id) == nil)

            await transport.configure(.accept)
            let retry = try Self.drainer(journal, transport: transport, at: deadline.addingTimeInterval(1))
            #expect(try await retry.drain().map(\.status) == [.delivered])
            #expect(await transport.submittedBytes.count == 1)
        }
    }

    @Test
    func attachmentTransferGonePreservesTheFileAndClinicalBytes() async throws {
        try await DeliveryFixture.withJournal { journal, _ in
            let (payload, declaration) = try RecordingDeliveryFixture.make()
            let checkpoint = try await journal.checkpoint(for: DeliveryFixture.sourceID)
            let id = try #require(await journal.stage(from: checkpoint, nextCursor: Data([1]), payloads: [payload]).first)
            let file = try #require(await journal.recordingReferences(for: id).first)
            let transfer = try await journal.prepareRecordingTransfer(recordingID: file.id, deliveryID: id, declaration: declaration)
            let fileURL = try await journal.recordingURL(for: file.id)
            let original = try Data(contentsOf: fileURL)
            let transport = RecordingTransferTransport(transfer)
            await transport.configure(.goneAtDeclaration)
            let outcomes = try await Self.drainer(journal, transport: transport).drain()
            guard case .waiting(let deadline) = try #require(outcomes.first).status else {
                Issue.record("A transfer 410 did not preserve the record")
                return
            }
            #expect(try await journal.pendingDeliveryIDs() == [id])
            #expect(try await journal.reclaimRecordingFiles() == 0)
            #expect(try Data(contentsOf: fileURL) == original)
            let replay = try #require(await journal.prepareAttempt(id, at: deadline.addingTimeInterval(1)))
            #expect(replay.bytes == payload.bytes)
        }
    }
}
