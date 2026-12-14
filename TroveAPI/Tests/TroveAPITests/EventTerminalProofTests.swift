// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import HTTPTypes
import OpenAPIRuntime
import Testing
@testable import TroveAPIClient


struct EventTerminalProofTests {
    enum Mixed: CaseIterable {
        case omission, receipt, nullOmission, wrongType, nullReceiptField
    }

    enum TerminalReply: CaseIterable {
        case closure, receipt, lookupReceipt
    }

    @Test(arguments: Mixed.allCases, [false, true])
    func mixedProofPreservesRecordingAfterReopen(mixed: Mixed, direct: Bool) async throws {
        try await DeliveryFixture.withJournal { journal, url in
            let attempt = try await Self.stageRecording(in: journal)
            let file = try #require(attempt.recordings.first)
            let path = try await journal.recordingURL(for: file.id)
            let bytes = try Data(contentsOf: path)
            var problem = Self.closure(for: attempt)
            switch mixed {
            case .nullOmission: problem["omissionClosure"] = NSNull()
            case .wrongType: problem["omissionClosure"] = 7
            case .nullReceiptField: problem["eventId"] = NSNull()
            case .omission: problem["omissionClosure"] = "foreign-omission"
            case .receipt: problem.merge(try Self.receipt(for: attempt)) { _, new in new }
            }
            let fence = JournalSessionFence()
            if direct {
                try await Self.checkDirectRefusal(problem, mixed: mixed, attempt: attempt, journal: journal, fence: fence)
            } else {
                let drainer = try Self.drainer(journal, client: Self.client(status: .ok, object: [problem]), fence: fence)
                let result = try #require(await drainer.drain().first)
                guard case .waiting = result.status else {
                    Issue.record("Mixed evidence must leave the member available for retry")
                    return
                }
            }
            await journal.close()
            let reopened = try EventDeliveryJournal(url: url, scope: DeliveryFixture.scope, mode: .openExisting)
            #expect(try await reopened.pendingDeliveryIDs() == [attempt.deliveryID])
            #expect(try await reopened.loadAttempt(attempt.deliveryID).bytes == attempt.bytes)
            #expect(try await reopened.receipt(for: attempt.deliveryID) == nil)
            #expect(try await reopened.reclaimRecordingFiles() == 0)
            #expect(try Data(contentsOf: path) == bytes)
            await reopened.close()
        }
    }

    @Test(arguments: TerminalReply.allCases)
    func invalidationAtLastSessionCheckPreventsTerminalWrite(reply: TerminalReply) async throws {
        try await DeliveryFixture.withJournal { journal, _ in
            let attempt = try await Self.stageRecording(in: journal)
            let fence = JournalSessionFence()
            let gate = ReplyGate()
            let object: Any
            switch reply {
            case .closure: object = [Self.closure(for: attempt)]
            case .receipt: object = try [Self.receipt(for: attempt)]
            case .lookupReceipt:
                _ = try #require(await journal.prepareAttempt(attempt.deliveryID))
                object = try Self.receipt(for: attempt)
            }
            let client = try Self.client(status: .ok, object: object) { await gate.arm() }
            let drainer = try Self.drainer(journal, client: client, fence: fence) { await gate.checked(fence) }
            await #expect(throws: EventDeliveryDrainer.DeliveryError.authenticationRequired) { try await drainer.drain() }
            #expect(await gate.invalidated)
            #expect(try await journal.pendingDeliveryIDs() == [attempt.deliveryID])
            #expect(try await journal.loadAttempt(attempt.deliveryID).bytes == attempt.bytes)
            #expect(try await journal.receipt(for: attempt.deliveryID) == nil)
            #expect(try await journal.reclaimRecordingFiles() == 0)
            let file = try #require(attempt.recordings.first)
            #expect(try Data(contentsOf: await journal.recordingURL(for: file.id)).count == file.byteCount)
        }
    }

    @Test
    func lateClosurePreservesCommittedCustody() async throws {
        try await DeliveryFixture.withJournal { journal, _ in
            let attempt = try await Self.stageRecording(in: journal)
            let fence = JournalSessionFence()
            let receipt = DeliveryFixture.receipt(attempt)
            try await journal.recordEventReceipt(receipt, for: attempt.deliveryID, fence: fence)
            let problem = Components.Schemas.ProblemDetails(
                title: "Closed", status: 410, eventClosure: attempt.commitment.closureBinding(installationID: DeliveryFixture.epoch)
            )
            #expect(try await !journal.recordCollectionClosure(problem, for: attempt, installationID: DeliveryFixture.epoch, fence: fence))
            #expect(try await journal.receipt(for: attempt.deliveryID) == receipt)
            #expect(try await journal.reclaimRecordingFiles() == 1)
        }
    }

    @Test
    func directSuccessRejectsReceiptWithClosureFields() async throws {
        try await DeliveryFixture.withJournal { journal, _ in
            let attempt = try await Self.stageRecording(in: journal)
            let mixed = try Self.receipt(for: attempt).merging(Self.closure(for: attempt)) { first, _ in first }
            let client = try Self.client(status: .ok, object: mixed)
            await #expect(throws: (any Error).self) { try await client.postParticipantSourcesSourceIdEvents(Self.input(attempt)) }
        }
    }
}


extension EventTerminalProofTests {
    actor ReplyGate {
        private var checksRemaining: Int?
        private(set) var invalidated = false

        func arm(checks: Int = 2) { checksRemaining = checks }

        func checked(_ fence: JournalSessionFence) {
            guard let remaining = checksRemaining else {
                return
            }
            checksRemaining = remaining - 1
            // The response check and then the per-member check both observed the old session.
            if remaining == 1 {
                fence.invalidate()
                invalidated = true
            }
        }
    }

    private struct Reply: ClientTransport {
        let status: HTTPResponse.Status
        let bytes: Data?
        let onReply: @Sendable () async -> Void

        func send(_ request: HTTPRequest, body: HTTPBody?, baseURL: URL, operationID: String) async throws -> (HTTPResponse, HTTPBody?) {
            await onReply()
            let type = status.code >= 400 ? "application/problem+json" : "application/json"
            return (.init(status: status, headerFields: [.contentType: type]), bytes.map { HTTPBody($0) })
        }
    }

    static func client(status: HTTPResponse.Status, object: Any, onReply: @escaping @Sendable () async -> Void = {}) throws -> Client {
        try client(status: status, bytes: JSONSerialization.data(withJSONObject: object), onReply: onReply)
    }

    static func client(status: HTTPResponse.Status, bytes: Data?, onReply: @escaping @Sendable () async -> Void = {}) throws -> Client {
        try Client(
            serverURL: #require(URL(string: DeliveryFixture.scope.backend)),
            configuration: .trove,
            transport: Reply(status: status, bytes: bytes, onReply: onReply)
        )
    }

    static func drainer(
        _ journal: EventDeliveryJournal, client: Client, fence: JournalSessionFence, validate: @escaping @Sendable () async throws -> Void = {}
    ) throws -> EventDeliveryDrainer {
        try .init(
            journal: journal,
            scope: journal.scope,
            client: client,
            fence: fence,
            validateSession: validate,
            now: { RecordingDeliveryFixture.start }
        )
    }

    private static func checkDirectRefusal(
        _ problem: [String: Any], mixed: Mixed, attempt: EventDeliveryJournal.Attempt, journal: EventDeliveryJournal, fence: JournalSessionFence
    ) async throws {
        let client = try Self.client(status: .gone, object: problem)
        if mixed == .nullOmission || mixed == .wrongType {
            await #expect(throws: ClientError.self) { try await client.postParticipantSourcesSourceIdEvents(Self.input(attempt)) }
        } else {
            let response = try await client.postParticipantSourcesSourceIdEvents(Self.input(attempt))
            let refusal = try response.gone.body.applicationProblemJson.details
            #expect(try await !journal.recordCollectionClosure(refusal, for: attempt, installationID: DeliveryFixture.epoch, fence: fence))
        }
    }

    static func stageRecording(in journal: EventDeliveryJournal, withReceipt: Bool = true) async throws -> EventDeliveryJournal.Attempt {
        let (payload, declaration) = try RecordingDeliveryFixture.make()
        let checkpoint = try await journal.checkpoint(for: DeliveryFixture.sourceID)
        let ids = try await journal.stage(from: checkpoint, nextCursor: Data([1]), payloads: [payload], recordingDeclarations: [[declaration]])
        let attempt = try await journal.loadAttempt(#require(ids.first))
        guard withReceipt else {
            return attempt
        }
        let file = try #require(attempt.recordings.first)
        let transfer = try #require(await journal.recordingTransfer(for: file.id))
        try await journal.recordRecordingReceipt(RecordingDeliveryFixture.receipt(transfer), for: file.id)
        return attempt
    }

    private static func receipt(for attempt: EventDeliveryJournal.Attempt) throws -> [String: Any] {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return try #require(JSONSerialization.jsonObject(with: encoder.encode(DeliveryFixture.receipt(attempt))) as? [String: Any])
    }

    private static func closure(for attempt: EventDeliveryJournal.Attempt) -> [String: Any] {
        ["title": "Closed", "status": 410, "eventClosure": attempt.commitment.closureBinding(installationID: DeliveryFixture.epoch)]
    }

    private static func input(_ attempt: EventDeliveryJournal.Attempt) -> Operations.PostParticipantSourcesSourceIdEvents.Input {
        .init(
            path: .init(sourceId: DeliveryFixture.sourceID.uuidString),
            headers: .init(troveSourceInstallationID: DeliveryFixture.epoch.uuidString, troveSourceCredential: "synthetic"),
            body: .json(.init(eventBase64: attempt.bytes.base64EncodedString(), targets: attempt.commitment.receiptLookup.targets))
        )
    }
}
