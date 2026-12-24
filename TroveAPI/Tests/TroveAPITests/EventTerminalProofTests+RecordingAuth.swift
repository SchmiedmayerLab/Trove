// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import HTTPTypes
import OpenAPIRuntime
import Testing
@testable import TroveAPIClient


extension EventTerminalProofTests {
    private struct RecordingRefusal: ClientTransport {
        let peer: RecordingTransferTransport
        let operation: String
        let status: HTTPResponse.Status
        let bytes: Data?
        let onRefusal: @Sendable () async -> Void

        func send(_ request: HTTPRequest, body: HTTPBody?, baseURL: URL, operationID: String) async throws -> (HTTPResponse, HTTPBody?) {
            guard operationID == operation else {
                return try await peer.send(request, body: body, baseURL: baseURL, operationID: operationID)
            }
            await onRefusal()
            return (.init(status: status, headerFields: [.contentType: "application/problem+json"]), bytes.map { HTTPBody($0) })
        }
    }

    @Test(arguments: [
        Operations.LookupParticipantRecordingTransferReceipt.id, Operations.DeclareParticipantRecordingTransfer.id,
        Operations.UploadParticipantRecordingTransfer.id
    ], [false, true])
    func recordingUnauthorizedStopsDrain(operation: String, empty: Bool) async throws {
        try await checkRecordingRefusal(operation: operation, status: .unauthorized, bytes: empty ? nil : Data("{".utf8))
    }

    @Test(arguments: [Operations.DeclareParticipantRecordingTransfer.id, Operations.UploadParticipantRecordingTransfer.id])
    func staleRecordingConflictPreservesSource(operation: String) async throws {
        let bytes = Data(#"{"title":"Conflict","status":409,"detail":"Source installation is not active"}"#.utf8)
        try await checkRecordingRefusal(operation: operation, status: .conflict, bytes: bytes)
    }

    private func checkRecordingRefusal(operation: String, status: HTTPResponse.Status, bytes: Data?) async throws {
        try await DeliveryFixture.withJournal { journal, url in
            let attempt = try await Self.stageRecording(in: journal, withReceipt: false)
            let file = try #require(attempt.recordings.first)
            let path = try await journal.recordingURL(for: file.id)
            let original = try Data(contentsOf: path)
            let transfer = try #require(await journal.recordingTransfer(for: file.id))
            let fence = JournalSessionFence()
            let gate = ReplyGate()
            let transport = RecordingRefusal(peer: .init(transfer), operation: operation, status: status, bytes: bytes) {
                if status == .conflict { await gate.arm(checks: 1) }
            }
            let client = Client(serverURL: try #require(URL(string: DeliveryFixture.scope.backend)), configuration: .trove, transport: transport)
            let drainer = try Self.drainer(journal, client: client, fence: fence) { await gate.checked(fence) }
            for _ in 0..<2 {
                await #expect(throws: EventDeliveryDrainer.DeliveryError.authenticationRequired) { try await drainer.drain() }
            }
            #expect(await gate.invalidated == (status == .conflict))
            await journal.close()
            let reopened = try EventDeliveryJournal(url: url, scope: journal.scope, mode: .openExisting)
            #expect(try await !reopened.sourceSetup(for: DeliveryFixture.epoch).isRevoked)
            #expect(try await reopened.status(for: attempt.deliveryID) == .pending)
            #expect(try await reopened.loadAttempt(attempt.deliveryID).bytes == attempt.bytes)
            #expect(try await reopened.recordingTransfer(for: file.id)?.receipt == nil)
            #expect(try await reopened.reclaimRecordingFiles() == 0)
            #expect(try Data(contentsOf: path) == original)
            await reopened.close()
        }
    }

    /// No open study can receive the recording, so the record ends together with its file.
    @Test(arguments: [Operations.DeclareParticipantRecordingTransfer.id, Operations.UploadParticipantRecordingTransfer.id])
    func provenTransferClosureEndsTheRecord(operation: String) async throws {
        try await DeliveryFixture.withJournal { journal, _ in
            let attempt = try await Self.stageRecording(in: journal, withReceipt: false)
            let file = try #require(attempt.recordings.first)
            let peer = RecordingTransferTransport(try #require(await journal.recordingTransfer(for: file.id)))
            let client = Client(serverURL: try #require(URL(string: DeliveryFixture.scope.backend)), configuration: .trove, transport: peer)
            let drainer = try Self.drainer(journal, client: client, fence: .init())
            await peer.configure(.goneAtDeclaration)
            if operation == Operations.DeclareParticipantRecordingTransfer.id {
                _ = try await drainer.drain()
                #expect(try await journal.pendingDeliveryIDs() == [attempt.deliveryID])
                try await journal.deferRetry(attempt.deliveryID, until: RecordingDeliveryFixture.start)
            }
            await peer.configure(.closed(operation: operation, installationID: DeliveryFixture.epoch))
            let statuses = try await drainer.drain().map(\.status)
            #expect(statuses == [.removed])
            #expect(try await journal.pendingDeliveryIDs().isEmpty)
            #expect(try await journal.reclaimRecordingFiles() == 1)
        }
    }
}
