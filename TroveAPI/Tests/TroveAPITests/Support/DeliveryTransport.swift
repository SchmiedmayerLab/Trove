//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import GroveFHIRContract
import HTTPTypes
import OpenAPIRuntime
import Testing
import TroveAPIClient


/// Synthetic HTTP peer for the real generated client; not a replacement for receiver/FHIR acceptance.
actor DeliveryTransport: ClientTransport {
    enum ClosureMutation: Sendable {
        case none, missing, payload, consent, output, source, installation
    }

    enum Behavior: Sendable {
        case accept
        case loseFirstResponse
        case reject(Int)
        case rejectFirst
        case mismatch
        case mismatchFirst
        case rateLimit
        case unavailable(retryAfter: String)
        case malformedReceipt
        case malformedBatchMembers
        case oversizedBatchResponse
        case partialLoss(Int)
        case responseCountDelta(Int)
        case reverseResults
        case invalidAndUnauthorized
        case problemStatus(Int)
        case closure(ClosureMutation)
        case mixedClosures
        case lookupGone
    }

    private static var wireLimits: EventSubmissionLimits.Configuration {
        get throws {
            try .init(
                recordBytes: EventSubmissionLimits.maximumEventBytes,
                bundleBytes: EventSubmissionLimits.maximumBundleBytes,
                envelopeBytes: EventSubmissionLimits.maximumEnvelopeBytes
            )
        }
    }

    private var behavior: Behavior = .accept
    private var receipts: [String: Components.Schemas.EventReceipt] = [:]
    private var replyAction: (@Sendable () async -> Void)?
    private(set) var paths: [String] = []
    private(set) var installationHeaders: [(id: String?, credential: String?)] = []
    private(set) var submittedBundleBytes: [Data] = []
    private(set) var submittedBytes: [Data] = []
    private(set) var submittedBatches: [Components.Schemas.EventBatchSubmission] = []
    private(set) var batchBodyBytes: [Int] = []
    private(set) var compressedBatches: [Bool] = []
    private(set) var batchResponseBytes: [Int] = []
    private(set) var batchSourceIDs: [UUID] = []

    func configure(_ behavior: Behavior) {
        self.behavior = behavior
    }

    func onReply(_ action: @escaping @Sendable () async -> Void) {
        replyAction = action
    }

    func send(_ request: HTTPRequest, body: HTTPBody?, baseURL: URL, operationID: String) async throws -> (HTTPResponse, HTTPBody?) {
        let body = try #require(body)
        let bytes = try await Data(collecting: body, upTo: EventSubmissionLimits.maximumEnvelopeBytes)
        let path = try #require(request.path)
        paths.append(path)
        let installationHeader = try #require(HTTPField.Name("Trove-Source-Installation-ID"))
        let credentialHeader = try #require(HTTPField.Name("Trove-Source-Credential"))
        installationHeaders.append((request.headerFields[installationHeader], request.headerFields[credentialHeader]))
        #expect(baseURL.absoluteString == DeliveryFixture.scope.backend)
        let response: (HTTPResponse, HTTPBody?)
        if path.hasSuffix("/event-receipts/lookup") {
            let lookup = try JSONDecoder().decode(Components.Schemas.EventReceiptLookup.self, from: bytes)
            if case .lookupGone = behavior {
                response = rejected(410)
            } else if let receipt = receipts[lookup.producerEventIdentifier.value] {
                #expect(lookup.payloadSHA256 == receipt.payloadSHA256)
                response = try encoded(receipt)
            } else {
                response = rejected(404)
            }
        } else {
            let components = path.split(separator: "/")
            let sourceIndex = try #require(components.firstIndex(of: "sources"))
            let sourceID = try #require(UUID(uuidString: String(components[sourceIndex + 1])))
            if path.hasSuffix("/events"), case .closure(let mutation) = behavior {
                let event = try JSONDecoder().decode(Components.Schemas.EventSubmission.self, from: bytes)
                let problem = try closure(event, sourceID: sourceID, mutation: mutation)
                let body = HTTPBody(try JSONEncoder().encode(problem))
                response = (.init(status: .gone, headerFields: [.contentType: "application/problem+json"]), body)
            } else {
                #expect(path.hasSuffix("/record-bundles"))
                response = try submit(bytes, sourceID: sourceID)
            }
        }
        let action = replyAction
        replyAction = nil
        await action?()
        return response
    }

    private func submit(_ bytes: Data, sourceID: UUID) throws -> (HTTPResponse, HTTPBody?) {
        let submission = try JSONDecoder().decode(Components.Schemas.RecordBundleSubmission.self, from: bytes)
        let packed = try RecordBundleTransport.decodedBundle(submission, limits: Self.wireLimits)
        let graph = try (try? ExchangeGraph(validating: packed, kind: .active)) ?? ExchangeGraph(validating: packed, kind: .retraction)
        let records = try graph.records()
        let requests = try submission.records.map { member in
            let record = try #require(records.first {
                $0.version.identifier.identifier.system.rawValue == member.commitment.producerEventIdentifier.system
                    && $0.version.identifier.identifier.value == member.commitment.producerEventIdentifier.value
            })
            let original = try ExchangeRecordBytes(record).restoring(entryFullURLs: member.entryFullUrls)
            return Components.Schemas.EventSubmission(eventBase64: original.json.base64EncodedString(), targets: member.commitment.targets)
        }
        submittedBundleBytes.append(packed)
        let batch = Components.Schemas.EventBatchSubmission(events: requests)
        let priorCount = submittedBytes.count
        submittedBatches.append(batch)
        batchBodyBytes.append(bytes.count)
        compressedBatches.append(submission.bundleCompression != nil)
        batchSourceIDs.append(sourceID)
        for request in batch.events { submittedBytes.append(try #require(Data(base64Encoded: request.eventBase64))) }
        if case .problemStatus(let code) = behavior, code != 401 {
            try #require(batch.events.count == 3)
            return try encoded([
                Components.Schemas.EventBatchResult.EventReceipt(admit(batch.events[0], sourceID: sourceID)),
                .ProblemDetails(closure(batch.events[1], sourceID: sourceID, mutation: .none)),
                .ProblemDetails(.init(title: "Synthetic status", status: code))
            ])
        }
        if case .oversizedBatchResponse = behavior {
            let receipts = try batch.events.map { try admit($0, sourceID: sourceID) }
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            let bytes = try Data(repeating: 32, count: 257 * 1024) + encoder.encode(receipts)
            return (.init(status: .ok, headerFields: [.contentType: "application/json"]), HTTPBody(bytes))
        }
        if case .malformedBatchMembers = behavior {
            return try mixedResponse(batch, sourceID: sourceID)
        }
        return try reply(to: batch, sourceID: sourceID, priorCount: priorCount)
    }

    private func mixedResponse(
        _ batch: Components.Schemas.EventBatchSubmission, sourceID: UUID
    ) throws -> (HTTPResponse, HTTPBody?) {
        try #require(batch.events.count == 5)
        let receipt = try admit(batch.events[0], sourceID: sourceID)
        let refusal = try closure(batch.events[4], sourceID: sourceID, mutation: .none)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let members = try [
            String(decoding: encoder.encode(receipt), as: UTF8.self),
            #"{"title":"Malformed closure","status":410,"eventClosure":[]}"#,
            #"{"title":"Malformed status","status":"410"}"#,
            #"{"title":"Invalid status","status":200}"#,
            String(decoding: encoder.encode(refusal), as: UTF8.self)
        ]
        return (.init(status: .ok, headerFields: [.contentType: "application/json"]), HTTPBody("[" + members.joined(separator: ",") + "]"))
    }

    private func reply(
        to batch: Components.Schemas.EventBatchSubmission, sourceID: UUID, priorCount: Int
    ) throws -> (HTTPResponse, HTTPBody?) {
        if case .reject(let code) = behavior {
            return rejected(code)
        }
        if case .malformedReceipt = behavior {
            return (HTTPResponse(status: .ok, headerFields: [.contentType: "application/json"]), HTTPBody("{}"))
        }
        if case .rateLimit = behavior {
            return (HTTPResponse(status: .tooManyRequests, headerFields: [.retryAfter: "120"]), nil)
        }
        if case .unavailable(let deadline) = behavior {
            var response = rejected(503)
            response.0.headerFields[.retryAfter] = deadline
            return response
        }
        var results: [Components.Schemas.EventBatchResult] = []
        for (index, request) in batch.events.enumerated() {
            if case .closure(let mutation) = behavior {
                results.append(.ProblemDetails(try closure(request, sourceID: sourceID, mutation: mutation)))
            } else if case .mixedClosures = behavior, index > 0 {
                // Replay the first member's proof against the second. The third gets its own exact proof.
                let event = index == 1 ? batch.events[0] : request
                results.append(.ProblemDetails(try closure(event, sourceID: sourceID, mutation: .none)))
            } else if case .rejectFirst = behavior, priorCount + index == 0 {
                results.append(.ProblemDetails(.init(title: "Synthetic rejection", status: 422)))
            } else {
                results.append(.EventReceipt(try admit(request, sourceID: sourceID)))
            }
            if case .partialLoss(let count) = behavior, submittedBatches.count == 1, index + 1 == count {
                throw URLError(.networkConnectionLost)
            }
        }
        if case .loseFirstResponse = behavior, submittedBatches.count == 1 { throw URLError(.networkConnectionLost) }
        return try encoded(altered(results))
    }

    private func altered(_ original: [Components.Schemas.EventBatchResult]) throws -> [Components.Schemas.EventBatchResult] {
        var results = original
        if case .mismatchFirst = behavior, case .EventReceipt(var receipt) = results[0] {
            receipt.payloadSHA256 = String(repeating: "0", count: 64)
            results[0] = .EventReceipt(receipt)
        }
        if case .responseCountDelta(let delta) = behavior {
            if delta < 0 { results.removeLast() } else { results.append(try #require(results.first)) }
        }
        if case .reverseResults = behavior { results.reverse() }
        if case .invalidAndUnauthorized = behavior {
            return [200, 401].map { .ProblemDetails(.init(title: "Synthetic status", status: $0)) }
        }
        if case .problemStatus(let code) = behavior { results[results.count - 1] = .ProblemDetails(.init(title: "Synthetic status", status: code)) }
        return results
    }

    private func closure(
        _ request: Components.Schemas.EventSubmission, sourceID: UUID, mutation: ClosureMutation
    ) throws -> Components.Schemas.ProblemDetails {
        let commitment = try commitment(request, sourceID: sourceID)
        var targets = commitment.targetIntent.targets
        let first = try #require(targets.first)
        if mutation == .consent { targets[0] = .init(consentID: UUID(), outputFullURLs: first.outputFullURLs) }
        if mutation == .output { targets[0] = .init(consentID: first.consentID, outputFullURLs: ["urn:uuid:other"]) }
        let binding = try EventSubmissionCommitment.closureBinding(
            sourceID: mutation == .source ? UUID() : sourceID,
            installationID: mutation == .installation ? UUID() : DeliveryFixture.epoch,
            payloadSHA256: mutation == .payload ? String(repeating: "0", count: 64) : commitment.payloadSHA256,
            targetIntentSHA256: EventTargetIntent(targets: targets).sha256
        )
        return .init(title: "Closed", status: 410, eventClosure: mutation == .missing ? nil : binding)
    }

    private func commitment(
        _ request: Components.Schemas.EventSubmission, sourceID: UUID
    ) throws -> EventSubmissionCommitment {
        let original = try #require(Data(base64Encoded: request.eventBase64))
        return try EventSubmissionCommitment(
            sourceID: sourceID,
            originalBytes: original,
            targets: request.targets.map { .init(consentID: try #require(UUID(uuidString: $0.consentId)), outputFullURLs: $0.outputFullUrls) }
        )
    }

    private func admit(_ request: Components.Schemas.EventSubmission, sourceID: UUID) throws -> Components.Schemas.EventReceipt {
        let commitment = try commitment(request, sourceID: sourceID)
        var receipt = receipts[commitment.producerEventIdentifier.value] ?? .init(
            eventId: UUID().uuidString,
            sourceId: sourceID.uuidString.lowercased(),
            producerEventIdentifier: commitment.producerEventIdentifier,
            payloadSHA256: commitment.payloadSHA256,
            targetIntentSHA256: commitment.targetIntent.sha256,
            receivedAt: Date(timeIntervalSince1970: 1_700_000_000),
            nodeCount: commitment.nodeCount
        )
        receipts[commitment.producerEventIdentifier.value] = receipt
        if case .mismatch = behavior { receipt.payloadSHA256 = String(repeating: "0", count: 64) }
        return receipt
    }
}


extension DeliveryTransport {
    private func encoded(_ receipt: some Encodable) throws -> (HTTPResponse, HTTPBody?) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(TroveDateTranscoder().encode(date))
        }
        let bytes = try encoder.encode(receipt)
        if receipt is [Components.Schemas.EventBatchResult] {
            batchResponseBytes.append(bytes.count)
        }
        return (HTTPResponse(status: .ok, headerFields: [.contentType: "application/json"]), HTTPBody(bytes))
    }

    private func rejected(_ code: Int) -> (HTTPResponse, HTTPBody?) {
        let bytes = Data("{\"type\":\"about:blank\",\"title\":\"Synthetic Rejection\",\"status\":\(code)}".utf8)
        return (HTTPResponse(status: .init(code: code), headerFields: [.contentType: "application/problem+json"]), HTTPBody(bytes))
    }
}
