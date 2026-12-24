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
import TroveAPITypes


/// Performs bounded delivery passes with a captured-session client. Owns no token, timer or source checkpoint.
public actor EventDeliveryDrainer {
    public struct Outcome: Sendable, Equatable {
        public let deliveryID: UUID
        public let status: EventDeliveryJournal.DeliveryStatus
    }

    public enum DeliveryError: Error, Equatable {
        case drainInProgress
        case authenticationRequired
        case recordingTransportRequired
    }

    private enum Response {
        case receipt(Components.Schemas.EventReceipt)
        case collectionClosure(Components.Schemas.ProblemDetails, installationID: UUID)
        case unconfirmed
        case inactiveInstallation
        case status(Int, retryAfter: Date? = nil)
    }

    enum BatchError: Error {
        case invalidResponse
        /// The server refused the envelope, so it judged no record on its own.
        case refused

        static func refuses(_ code: Int) -> Bool { (400..<500).contains(code) && ![408, 410, 429].contains(code) }
    }

    let journal: EventDeliveryJournal
    private let limits: EventSubmissionLimits.Configuration
    let fence: JournalSessionFence
    let client: any APIProtocol
    private let validateSession: @Sendable () async throws -> Void
    let now: @Sendable () -> Date
    private let recordings: RecordingTransferDrainer
    private var isDraining = false
    private var removed: Set<UUID> = []
    private var authenticationFailed = false

    /// The caller supplies the existing authenticated client for exactly this scope and session generation.
    public init(
        journal: EventDeliveryJournal,
        scope: EventDeliveryJournal.Scope,
        client: any APIProtocol,
        fence: JournalSessionFence,
        limits: EventSubmissionLimits.Configuration = .standard,
        validateSession: @escaping @Sendable () async throws -> Void,
        now: @escaping @Sendable () -> Date = { Date() }
    ) throws {
        guard journal.scope == scope else { throw EventDeliveryJournal.JournalError.wrongScope }
        self.journal = journal
        self.limits = limits
        self.fence = fence
        self.client = client
        self.validateSession = validateSession
        self.now = now
        recordings = try .init(journal: journal, scope: scope, client: client, fence: fence, validateSession: validateSession)
    }

    /// A failed session stops this instance until a new captured-session drainer is constructed.
    /// Completed members remain committed when a later member fails or the task is cancelled.
    public func drain(limit: Int = 16) async throws -> [Outcome] {
        guard !isDraining else { throw DeliveryError.drainInProgress }
        isDraining = true
        removed = []
        defer { isDraining = false }
        try await checkSession()
        let ids = try await journal.readyDeliveryIDs(at: now(), limit: limit)
        var processed: [UUID] = []
        var batch = EventDeliveryBatch(packedAt: now(), limits: limits)
        for id in ids {
            try await checkSession()
            guard let attempt = try await journal.prepareAttempt(id, at: now()) else { continue }
            processed.append(id)
            guard try await requiresSubmission(attempt) else { continue }
            guard let member = try await prepareMember(for: attempt) else { continue }
            if try !batch.append(member) {
                try await deliver(batch)
                batch = EventDeliveryBatch(packedAt: now(), limits: limits)
                guard try batch.append(member) else {
                    throw EventDeliveryJournal.JournalError.capacityExceeded
                }
            }
            if batch.members.count == limits.batchRecords {
                try await deliver(batch)
                batch = EventDeliveryBatch(packedAt: now(), limits: limits)
            }
        }
        try await deliver(batch)
        var outcomes: [Outcome] = []
        for id in processed {
            try await checkSession()
            outcomes.append(Outcome(deliveryID: id, status: removed.contains(id) ? .removed : try await journal.status(for: id)))
        }
        try await reportOmissions()
        try await checkSession()
        return outcomes
    }

    func requireAuthentication() throws -> Never {
        authenticationFailed = true
        throw DeliveryError.authenticationRequired
    }

    func checkSession(after error: (any Error)? = nil) async throws {
        if let error = error as? ClientError, error.response?.status.code == 401 { try requireAuthentication() }
        try Task.checkCancellation()
        guard !authenticationFailed else { throw DeliveryError.authenticationRequired }
        try fence.whileActive(or: DeliveryError.authenticationRequired) {}
        do {
            try await validateSession()
        } catch {
            try Task.checkCancellation()
            try requireAuthentication()
        }
        try Task.checkCancellation()
    }
}


extension EventDeliveryDrainer {
    private func prepareMember(for attempt: EventDeliveryJournal.Attempt) async throws -> EventDeliveryBatch.Member? {
        do {
            let bindings = try await prepareRecordings(for: attempt)
            return try EventDeliveryBatch.Member(attempt, recordings: bindings)
        } catch let error as RecordingTransferDrainer.Failure {
            switch error {
            case .authenticationRequired:
                authenticationFailed = true
                throw DeliveryError.authenticationRequired
            case .unpreparedTransfer:
                throw DeliveryError.recordingTransportRequired
            case .transportFailed, .transferInProgress:
                try await checkSession()
                try await retry(attempt, notBefore: nil)
            case .rejected(let status):
                try await apply(.status(status), to: attempt)
            case .collectionClosed(let installationID):
                try await checkSession()
                try await finishClosure(of: attempt) {
                    try await journal.recordTransferClosure(for: attempt, installationID: installationID, fence: fence)
                }
            case .invalidReceipt, .fileChanged:
                try await checkSession()
                try await fence.commit(to: journal) { try $0.block(attempt.deliveryID, reason: .invalidReceipt) }
            }
            return nil
        } catch DeliveryJournalError.sourceRevoked {
            try await apply(.status(409), to: attempt)
            return nil
        }
    }

    private func prepareRecordings(for attempt: EventDeliveryJournal.Attempt) async throws -> [Components.Schemas.RecordingAttachmentBinding] {
        // For a record the server already accepted, a resubmission adds studies and uses the recordings it retains.
        guard !attempt.recordings.isEmpty, try await !journal.isAccepted(attempt) else {
            return []
        }
        do {
            _ = try await journal.activeSource(attempt.commitment.sourceID)
            var bindings: [Components.Schemas.RecordingAttachmentBinding] = []
            for file in attempt.recordings {
                try await checkSession()
                let receipt = try await recordings.transfer(file.id)
                try await checkSession()
                bindings.append(.init(attachmentPath: file.relativePath, transferId: receipt.transferId, artifactId: receipt.artifactId))
            }
            return bindings
        } catch DeliveryJournalError.sourceRevoked {
            if attempt.custodyWasUncertain {
                for file in attempt.recordings {
                    try await recordings.recoverReceipt(for: file.id)
                }
            }
            throw DeliveryJournalError.sourceRevoked
        }
    }

    private func requiresSubmission(_ attempt: EventDeliveryJournal.Attempt) async throws -> Bool {
        guard attempt.custodyWasUncertain else {
            return true
        }
        let response: Response
        do {
            try await checkSession()
            response = try await lookup(attempt)
            try await checkSession()
        } catch {
            try await checkSession(after: error)
            try await retry(attempt, notBefore: nil)
            return false
        }
        if case .status(404, _) = response {
            return true
        }
        try await apply(response, to: attempt)
        return false
    }

    private func deliver(_ batch: EventDeliveryBatch) async throws {
        guard let first = batch.members.first else {
            return
        }
        let responses: [Response]
        do {
            try await checkSession()
            responses = try await submit(batch)
            try await checkSession()
        } catch BatchError.refused {
            for member in batch.members {
                var single = EventDeliveryBatch(packedAt: now(), limits: limits)
                guard try single.append(member) else { throw EventDeliveryJournal.JournalError.capacityExceeded }
                try await deliver(single)
            }
            return
        } catch {
            try await checkSession(after: error)
            for member in batch.members { try await retry(member.attempt, notBefore: nil) }
            return
        }
        if responses.contains(where: { if case .inactiveInstallation = $0 { true } else { false } }) {
            try await fence.commit(to: journal) { try $0.recordInactiveInstallation(first.attempt.commitment.sourceID) }
        }
        for (member, response) in zip(batch.members, responses) {
            try await apply(response, to: member.attempt)
        }
    }

    private func apply(_ response: Response, to attempt: EventDeliveryJournal.Attempt) async throws {
        try await checkSession()
        switch response {
        case .inactiveInstallation:
            try await fence.commit(to: journal) { try $0.block(attempt.deliveryID, reason: .rejected(statusCode: 409)) }
        case .receipt(let receipt):
            do {
                try attempt.commitment.verify(receipt)
            } catch {
                try await fence.commit(to: journal) { try $0.block(attempt.deliveryID, reason: .invalidReceipt) }
                return
            }
            try await journal.recordEventReceipt(receipt, for: attempt.deliveryID, fence: fence)
        case .status(401, _):
            try requireAuthentication()
        case let .status(code, deadline) where code == 408 || code == 410 || code == 429 || (500...599).contains(code):
            try await retry(attempt, notBefore: deadline)
        case .unconfirmed:
            try await retry(attempt, notBefore: nil)
        case let .collectionClosure(problem, installationID):
            try await finishClosure(of: attempt) {
                try await journal.recordCollectionClosure(problem, for: attempt, installationID: installationID, fence: fence)
            }
        case .status(let code, _):
            try await fence.commit(to: journal) { try $0.block(attempt.deliveryID, reason: .rejected(statusCode: code)) }
        }
    }

    private func finishClosure(of attempt: EventDeliveryJournal.Attempt, _ retire: () async throws -> Bool) async throws {
        if try await retire() {
            removed.insert(attempt.deliveryID)
        } else {
            try await retry(attempt, notBefore: nil)
        }
    }

    private func retry(_ attempt: EventDeliveryJournal.Attempt, notBefore serverDeadline: Date?) async throws {
        let ceiling = min(300, 5 * pow(2, Double(min(attempt.attemptCount - 1, 6))))
        let delay = Double.random(in: ceiling * 0.8...ceiling)
        let deadline = max(now().addingTimeInterval(delay), serverDeadline ?? .distantPast)
        try await journal.deferRetry(attempt.deliveryID, until: deadline)
    }

    private func lookup(_ attempt: EventDeliveryJournal.Attempt) async throws -> Response {
        let response = try await client.lookupParticipantEventReceipt(.init(
            path: .init(sourceId: attempt.commitment.sourceID.uuidString.lowercased()), body: .json(attempt.commitment.receiptLookup)
        ))
        switch response {
        case .ok(let value): return .receipt(try value.body.json)
        case .badRequest: return .status(400)
        case .unauthorized: return .status(401)
        case .forbidden: return .status(403)
        case .notFound: return .status(404)
        case .conflict: return .status(409)
        case .contentTooLarge: return .status(413)
        case .internalServerError: return .status(500)
        case let .undocumented(code, payload): return .status(code, retryAfter: RetryAfter.deadline(payload.headerFields[.retryAfter], now: now()))
        }
    }

    private func submit(_ batch: EventDeliveryBatch) async throws -> [Response] {
        guard let first = batch.members.first, let submission = try batch.submission() else { throw BatchError.invalidResponse }
        let setup: EventDeliveryJournal.SourceSetup
        let credential: String
        do {
            setup = try await journal.activeSource(first.attempt.commitment.sourceID)
            credential = try await journal.installationCredential(for: setup.localID).base64EncodedString()
            try await checkSession()
            _ = try await journal.activeSource(first.attempt.commitment.sourceID)
        } catch EventDeliveryJournal.JournalError.sourceRevoked {
            return Array(repeating: .status(409), count: batch.members.count)
        }
        let response = try await client.submitParticipantRecordBundle(.init(
            path: .init(sourceId: first.attempt.commitment.sourceID.uuidString.lowercased()),
            headers: .init(troveSourceInstallationID: setup.localID.uuidString.lowercased(), troveSourceCredential: credential),
            body: .json(submission)
        ))
        return try submissionResponses(response, expectedCount: batch.members.count, installationID: setup.localID)
    }

    private func submissionResponses(
        _ response: Operations.SubmitParticipantRecordBundle.Output, expectedCount: Int, installationID: UUID
    ) throws -> [Response] {
        let failure: Response
        switch response {
        case .ok(let value):
            return try batchResponses(value.body.json, expectedCount: expectedCount, installationID: installationID)
        case .badRequest: failure = .status(400)
        case .unauthorized, .undocumented(statusCode: 401, _): try requireAuthentication()
        case .forbidden: failure = .status(403)
        case .notFound: failure = .status(404)
        case .conflict(let conflict):
            failure = try conflict.body.applicationProblemJson.reportsInactiveInstallation ? .inactiveInstallation : .status(409)
        case .contentTooLarge: failure = .status(413)
        case .unprocessableContent: failure = .status(422)
        case .internalServerError: failure = .status(500)
        case let .undocumented(code, payload): failure = .status(code, retryAfter: RetryAfter.deadline(payload.headerFields[.retryAfter], now: now()))
        }
        return try refusal(failure, expectedCount: expectedCount)
    }

    private func refusal(_ failure: Response, expectedCount: Int) throws -> [Response] {
        if expectedCount > 1, case .status(let code, _) = failure, BatchError.refuses(code) {
            throw BatchError.refused
        }
        return Array(repeating: failure, count: expectedCount)
    }

    private func batchResponses(
        _ results: [Components.Schemas.EventBatchResult], expectedCount: Int, installationID: UUID
    ) throws -> [Response] {
        if results.contains(where: { if case .ProblemDetails(let problem) = $0 { problem.status == 401 } else { false } }) {
            try requireAuthentication()
        }
        guard results.count == expectedCount else { throw BatchError.invalidResponse }
        return results.map { result in
            switch result {
            case .EventReceipt(let receipt): return .receipt(receipt)
            case .ProblemDetails(let problem) where problem.status == 410: return .collectionClosure(problem, installationID: installationID)
            case .ProblemDetails(let problem) where !(400...599).contains(problem.status): return .unconfirmed
            case .ProblemDetails(let problem):
                if problem.reportsInactiveInstallation {
                    return .inactiveInstallation
                }
                return .status(problem.status, retryAfter: RetryAfter.deadline(problem.retryAfter.map(String.init), now: now()))
            case .unconfirmed: return .unconfirmed
            }
        }
    }
}
