//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import HTTPTypes
import OpenAPIRuntime
import Testing
@testable import TroveAPIClient


extension EventDeliveryBatchTests {
    /// Refuses every request with several omissions.
    private struct OmissionBatchRefusal: ClientTransport {
        let peer: CollectionOmissionDeliveryTests.OmissionTransport

        func send(_ request: HTTPRequest, body: HTTPBody?, baseURL: URL, operationID: String) async throws -> (HTTPResponse, HTTPBody?) {
            let bytes = try await Data(collecting: #require(body), upTo: EventSubmissionLimits.maximumEnvelopeBytes)
            let object = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: [Any]])
            guard object["omissions"]?.count == 1 else {
                let problem = HTTPBody(#"{"title":"Bad Request","status":400}"#)
                return (.init(status: .badRequest, headerFields: [.contentType: "application/problem+json"]), problem)
            }
            return try await peer.send(request, body: HTTPBody(bytes), baseURL: baseURL, operationID: operationID)
        }
    }

    /// Refusing a request with several records says nothing about each of them.
    @Test(arguments: [400, 403, 409, 413, 422])
    func refusedRequestBlocksOnlyTheRecordRefusedAlone(statusCode: Int) async throws {
        try await DeliveryFixture.withJournal { journal, _ in
            let ids = try await Self.stage(journal, count: 3)
            let refused = try await journal.loadAttempt(ids[1]).bytes
            let transport = DeliveryTransport()
            await transport.configure(.rejectBatches(statusCode, containing: refused))
            let statuses = try await Self.drainer(journal, transport: transport).drain().map(\.status)
            #expect(statuses == [.delivered, .blocked(.rejected(statusCode: statusCode)), .delivered])
            let sizes = await transport.submittedBatches.map(\.events.count)
            #expect(sizes == [3, 1, 1, 1])
        }
    }

    @Test
    func refusedOmissionRequestIsRepeatedForEachOmission() async throws {
        try await DeliveryFixture.withJournal { journal, _ in
            let omissions = try ["first", "second"].map {
                try CollectionOmissionDeliveryTests.omission(value: $0, consents: [DeliveryFixture.consentID])
            }
            try await CollectionOmissionDeliveryTests.stage(omissions, in: journal, cursor: Data([1]))
            let transport = OmissionBatchRefusal(peer: .init(behavior: .acceptOnly(1)))
            _ = try await EventDeliveryDrainerTests.drainer(journal, transport: transport).drain()
            #expect(try await journal.pendingOmissionIDs().isEmpty)
        }
    }

    @Test(arguments: [408, 410, 429, 503])
    func temporaryRefusalKeepsTheBatchTogether(statusCode: Int) async throws {
        try await DeliveryFixture.withJournal { journal, _ in
            let ids = try await Self.stage(journal, count: 2)
            let transport = DeliveryTransport()
            await transport.configure(.reject(statusCode))
            let outcomes = try await Self.drainer(journal, transport: transport).drain()
            let areWaiting = outcomes.allSatisfy(Self.waiting)
            #expect(areWaiting)
            #expect(try await journal.pendingDeliveryIDs() == ids)
            #expect(await transport.submittedBatches.count == 1)
        }
    }

    @Test(arguments: ["31536000", "Fri, 15 Jan 2100 08:00:00 GMT"])
    func longRetryAfterWaitsForOneDayAtMost(header: String) async throws {
        try await DeliveryFixture.withJournal { journal, _ in
            _ = try await Self.stage(journal, count: 1)
            let transport = DeliveryTransport()
            await transport.configure(.unavailable(retryAfter: header))
            let statuses = try await Self.drainer(journal, transport: transport).drain().map(\.status)
            #expect(statuses == [.waiting(until: Self.start.addingTimeInterval(86_400))])
        }
    }

    /// The server keeps the recording of an accepted record, so a study that joins later needs no second upload.
    @Test
    func recordingOfAnAcceptedRecordIsNotUploadedAgain() async throws {
        try await DeliveryFixture.withJournal { journal, _ in
            let first = try await EventTerminalProofTests.stageRecording(in: journal)
            try await journal.recordReceipt(DeliveryFixture.receipt(first), for: first.deliveryID)
            let later = UUID()
            var (payload, declaration) = try RecordingDeliveryFixture.make()
            payload = .init(
                bytes: payload.bytes,
                targets: [.init(consentID: later, outputFullURLs: [declaration.outputFullUrl])],
                recordings: payload.recordings
            )
            declaration.targets = [.init(consentId: later.uuidString.lowercased(), outputFullUrls: [declaration.outputFullUrl])]
            let checkpoint = try await journal.checkpoint(for: DeliveryFixture.sourceID)
            _ = try await journal.stage(from: checkpoint, nextCursor: Data([2]), payloads: [payload], recordingDeclarations: [[declaration]])
            let transport = DeliveryTransport()
            let statuses = try await Self.drainer(journal, transport: transport).drain().map(\.status)
            #expect(statuses == [.delivered])
            let onlySubmission = await transport.paths.allSatisfy { $0.hasSuffix("/record-bundles") }
            #expect(onlySubmission)
        }
    }
}
