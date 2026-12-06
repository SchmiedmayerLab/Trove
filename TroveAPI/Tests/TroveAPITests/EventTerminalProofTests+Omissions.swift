// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import Testing
@testable import TroveAPIClient


extension EventTerminalProofTests {
    enum AuthReply: CaseIterable {
        case empty, malformed, short, complete, extra, malformedMember

        func client() throws -> Client {
            let unauthorized: [String: Any] = ["title": "Unauthorized", "status": 401]
            let inactive: [String: Any] = ["title": "Conflict", "status": 409, "detail": "Source installation is not active"]
            switch self {
            case .empty: return try EventTerminalProofTests.client(status: .unauthorized, bytes: nil)
            case .malformed: return try EventTerminalProofTests.client(status: .unauthorized, bytes: Data("{".utf8))
            case .malformedMember:
                let malformed: [String: Any] = ["title": "Unauthorized", "status": 401, "detail": 7]
                return try EventTerminalProofTests.client(status: .ok, object: [inactive, malformed])
            case .short: return try EventTerminalProofTests.client(status: .ok, object: [unauthorized])
            case .complete: return try EventTerminalProofTests.client(status: .ok, object: [inactive, unauthorized])
            case .extra: return try EventTerminalProofTests.client(status: .ok, object: [inactive, inactive, unauthorized])
            }
        }
    }

    @Test(arguments: ["eventClosure", "eventId", "retainedConsentIds", "receivedAt"], [false, true])
    func mixedOmissionDefersOnlyItsOwnRow(field: String, null: Bool) async throws {
        try await DeliveryFixture.withJournal { journal, url in
            let first = try CollectionOmissionDeliveryTests.omission()
            let second = try CollectionOmissionDeliveryTests.omission(value: UUID().uuidString.lowercased())
            try await CollectionOmissionDeliveryTests.stage([first, second], in: journal, cursor: Data([1]))
            let ids = try await journal.pendingOmissionIDs()
            let source = DeliveryFixture.sourceID
            let results = try [first, second].map { omission -> [String: Any] in
                let wire = try omission.submission(id: omission.submissionID(sourceID: source))
                return ["title": "Closed", "status": 410, "omissionClosure": wire.closureBinding(sourceID: source)]
            }
            var mixed = results[0]
            mixed[field] = null ? NSNull() as Any : "foreign"
            let client = try Self.client(status: .ok, object: [mixed, results[1]])
            _ = try await Self.drainer(journal, client: client, fence: .init()).drain()
            await journal.close()
            let reopened = try EventDeliveryJournal(url: url, scope: journal.scope, mode: .openExisting)
            #expect(try await reopened.pendingOmissionIDs() == [ids[0]])
            #expect(try await reopened.omission(ids[0]) == first)
            guard case .waiting = try await reopened.omissionStatus(for: ids[0]) else {
                Issue.record("Mixed closure must remain retryable")
                return
            }
            await reopened.close()
        }
    }

    @Test(arguments: [false, true])
    func invalidationBeforeOmissionCommitKeepsExactRow(closure: Bool) async throws {
        try await DeliveryFixture.withJournal { journal, url in
            let omission = try CollectionOmissionDeliveryTests.omission()
            try await CollectionOmissionDeliveryTests.stage([omission], in: journal, cursor: Data([1]))
            let id = try #require(await journal.pendingOmissionIDs().first)
            let source = DeliveryFixture.sourceID
            let wire = try omission.submission(id: omission.submissionID(sourceID: source))
            let result: [String: Any] = closure
                ? ["title": "Closed", "status": 410, "omissionClosure": wire.closureBinding(sourceID: source)]
                : [
                    "omissionId": wire.omissionId, "sourceId": source.uuidString, "receivedAt": "2026-12-01T00:00:00Z",
                    "retainedConsentIds": wire.consentIds, "closedConsentIds": []
                ]
            let fence = JournalSessionFence()
            let gate = ReplyGate()
            let client = try Self.client(status: .ok, object: [result]) { await gate.arm() }
            let drainer = try Self.drainer(journal, client: client, fence: fence) { await gate.checked(fence) }
            await #expect(throws: EventDeliveryDrainer.DeliveryError.authenticationRequired) { try await drainer.drain() }
            #expect(await gate.invalidated)
            await journal.close()
            let reopened = try EventDeliveryJournal(url: url, scope: journal.scope, mode: .openExisting)
            #expect(try await reopened.pendingOmissionIDs() == [id])
            #expect(try await reopened.omission(id) == omission)
            await reopened.close()
        }
    }

    @Test(arguments: AuthReply.allCases, [false, true])
    func unauthorizedStopsBeforeSourceOrMemberWrites(reply: AuthReply, omissions: Bool) async throws {
        try await DeliveryFixture.withJournal { journal, url in
            if omissions {
                let rows = try [
                    CollectionOmissionDeliveryTests.omission(),
                    CollectionOmissionDeliveryTests.omission(value: UUID().uuidString.lowercased())
                ]
                try await CollectionOmissionDeliveryTests.stage(rows, in: journal, cursor: Data([1]))
            } else {
                _ = try await DeliveryFixture.stage(journal, changes: ["first"])
                _ = try await DeliveryFixture.stage(journal, changes: ["second"])
            }
            let client = try reply.client()
            let ids = try await journal.pendingDeliveryIDs()
            let omissionIDs = try await journal.pendingOmissionIDs()
            let drainer = try Self.drainer(journal, client: client, fence: .init())
            await #expect(throws: EventDeliveryDrainer.DeliveryError.authenticationRequired) { try await drainer.drain() }
            await #expect(throws: EventDeliveryDrainer.DeliveryError.authenticationRequired) { try await drainer.drain() }
            await journal.close()
            let reopened = try EventDeliveryJournal(url: url, scope: journal.scope, mode: .openExisting)
            #expect(try await !reopened.sourceSetup(for: DeliveryFixture.epoch).isRevoked)
            #expect(try await reopened.pendingDeliveryIDs() == ids)
            #expect(try await reopened.pendingOmissionIDs() == omissionIDs)
            for id in ids { #expect(try await reopened.status(for: id) == .pending) }
            for id in omissionIDs { #expect(try await reopened.omissionStatus(for: id) == .pending) }
            await reopened.close()
        }
    }

    @Test
    func malformedHTTPUnauthorizedStopsReceiptLookup() async throws {
        try await DeliveryFixture.withJournal { journal, _ in
            let id = try #require(await DeliveryFixture.stage(journal, changes: ["uncertain"]).first)
            _ = try #require(await journal.prepareAttempt(id))
            let client = try Self.client(status: .unauthorized, bytes: nil)
            let drainer = try Self.drainer(journal, client: client, fence: .init())
            await #expect(throws: EventDeliveryDrainer.DeliveryError.authenticationRequired) { try await drainer.drain() }
            #expect(try await journal.status(for: id) == .pending)
        }
    }

    @Test
    func ordinaryProblemsKeepExtensionFieldsAndOptionalNulls() throws {
        let bytes = Data(#"{"title":"Other","status":422,"detail":null,"eventClosure":null,"extension":{"value":1}}"#.utf8)
        let problem = try JSONDecoder().decode(Components.Schemas.ProblemDetails.self, from: bytes)
        #expect(problem.status == 422)
        #expect(problem.detail == nil)
        #expect(problem.additionalProperties.value.keys.contains("extension"))
    }
}
