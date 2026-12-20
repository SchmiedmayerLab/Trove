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

    private enum BatchError: Error { case invalidResponse }

    private let journal: EventDeliveryJournal
    private let limits: EventSubmissionLimits.Configuration
    private let fence: JournalSessionFence
    private let client: any APIProtocol
    private let validateSession: @Sendable () async throws -> Void
    private let now: @Sendable () -> Date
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
        recordings = try .init(journal: journal, scope: scope, client: client, fence: fence, validateSession: validateSession, now: now)
    }

    /// A failed session stops this instance until a new captured-session drainer is constructed.
    /// Completed members remain committed when a later member fails or the task is cancelled.
    public func drain(limit: Int? = nil) async throws -> [Outcome] {
        guard !isDraining else { throw DeliveryError.drainInProgress }
        isDraining = true
        removed = []
        defer { isDraining = false }
        try await checkSession()
        // The default selection page still drains multiple smaller Bundles when the packing budget is reduced.
        // A larger configured packing budget can select enough identifiers to fill that Bundle.
        let ids = try await journal.readyDeliveryIDs(at: now(), limit: limit ?? max(256, limits.packedRecords))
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
            if batch.members.count == limits.packedRecords {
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

    private func requireAuthentication() throws -> Never {
        authenticationFailed = true
        throw DeliveryError.authenticationRequired
    }

    private func checkSession(after error: (any Error)? = nil) async throws {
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
            case .transportFailed, .receiptExpired, .transferInProgress:
                try await checkSession()
                try await retry(attempt, notBefore: nil)
            case .rejected(let status):
                try await apply(.status(status), to: attempt)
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
        guard !attempt.recordings.isEmpty else {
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
            if try await journal.recordCollectionClosure(problem, for: attempt, installationID: installationID, fence: fence) {
                removed.insert(attempt.deliveryID)
            } else {
                try await retry(attempt, notBefore: nil)
            }
        case .status(let code, _):
            try await fence.commit(to: journal) { try $0.block(attempt.deliveryID, reason: .rejected(statusCode: code)) }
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
        case let .undocumented(code, payload): return .status(code, retryAfter: retryAfter(payload.headerFields[.retryAfter]))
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
        case let .undocumented(code, payload): failure = .status(code, retryAfter: retryAfter(payload.headerFields[.retryAfter]))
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
                return problem.reportsInactiveInstallation ? .inactiveInstallation : .status(problem.status)
            case .unconfirmed: return .unconfirmed
            }
        }
    }

    private func retryAfter(_ value: String?) -> Date? {
        guard let value, (1...128).contains(value.utf8.count) else {
            return nil
        }
        if value.utf8.allSatisfy({ (48...57).contains($0) }), let seconds = Double(value), seconds.isFinite {
            let deadline = now().addingTimeInterval(seconds)
            return deadline.timeIntervalSince1970 <= 253_402_300_799 ? deadline : nil
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        formatter.isLenient = false
        guard let deadline = formatter.date(from: value),
              deadline.timeIntervalSince1970.isFinite, deadline.timeIntervalSince1970 <= 253_402_300_799 else {
            return nil
        }
        return deadline
    }
}


extension EventDeliveryDrainer {
    private enum OmissionResponse {
        case inactiveInstallation
        case receipt(Components.Schemas.CollectionOmissionReceipt)
        case allTargetsClosed
        case unconfirmed
        case status(Int, retryAfter: Date? = nil)
    }
    /// Uploads ready target sets in batches with distinct submission IDs, so each receipt identifies one attempted set.
    private func reportOmissions() async throws {
        try await checkSession()
        let ids = try await journal.readyOmissionIDs(at: now(), limit: 128)
        var attempts: [EventDeliveryJournal.OmissionAttempt] = []
        for id in ids {
            try await checkSession()
            if let attempt = try await journal.prepareOmissionAttempt(id, at: now()) { attempts.append(attempt) }
        }
        for (sourceID, group) in Dictionary(grouping: attempts, by: \.sourceID).sorted(by: { $0.key.uuidString < $1.key.uuidString }) {
            var batch: [EventDeliveryJournal.OmissionAttempt] = []
            var submissionIDs: Set<UUID> = []
            for attempt in group {
                if submissionIDs.contains(attempt.submissionID) {
                    try await reportOmissions(batch, sourceID: sourceID)
                    batch.removeAll(keepingCapacity: true)
                    submissionIDs.removeAll(keepingCapacity: true)
                }
                batch.append(attempt)
                submissionIDs.insert(attempt.submissionID)
            }
            try await reportOmissions(batch, sourceID: sourceID)
        }
    }

    private func reportOmissions(_ attempts: [EventDeliveryJournal.OmissionAttempt], sourceID: UUID) async throws {
        let responses: [OmissionResponse]
        do {
            try await checkSession()
            responses = try await submitOmissions(attempts, sourceID: sourceID)
            try await checkSession()
        } catch {
            try await checkSession(after: error)
            for attempt in attempts { try await retryOmission(attempt, notBefore: nil) }
            return
        }
        if responses.contains(where: { if case .inactiveInstallation = $0 { true } else { false } }) {
            try await fence.commit(to: journal) { try $0.recordInactiveInstallation(sourceID) }
        }
        for (attempt, response) in zip(attempts, responses) {
            try await apply(response, to: attempt)
        }
    }

    private func apply(_ response: OmissionResponse, to attempt: EventDeliveryJournal.OmissionAttempt) async throws {
        try await checkSession()
        switch response {
        case .inactiveInstallation:
            try await fence.commit(to: journal) { try $0.blockOmission(attempt.queueID, reason: .rejected(statusCode: 409)) }
        case .receipt(let receipt):
            do {
                try await fence.commit(to: journal) { try $0.recordOmissionReceipt(receipt, for: attempt) }
            } catch EventDeliveryJournal.JournalError.receiptConflict {
                try await fence.commit(to: journal) { try $0.blockOmission(attempt.queueID, reason: .invalidReceipt) }
            }
        case .allTargetsClosed:
            try await fence.commit(to: journal) { try $0.removeOmissionAttempt(attempt) }
        case .unconfirmed:
            try await retryOmission(attempt, notBefore: nil)
        case let .status(code, deadline) where code == 408 || code == 429 || (500...599).contains(code):
            try await retryOmission(attempt, notBefore: deadline)
        case .status(let code, _):
            try await fence.commit(to: journal) { try $0.blockOmission(attempt.queueID, reason: .rejected(statusCode: code)) }
        }
    }

    private func submitOmissions(_ attempts: [EventDeliveryJournal.OmissionAttempt], sourceID: UUID) async throws -> [OmissionResponse] {
        let setup: EventDeliveryJournal.SourceSetup
        do {
            setup = try await journal.activeSource(sourceID)
        } catch EventDeliveryJournal.JournalError.sourceRevoked {
            return Array(repeating: .status(409), count: attempts.count)
        }
        let credential = try await journal.installationCredential(for: setup.localID).base64EncodedString()
        try await checkSession()
        let response = try await client.submitParticipantOmissions(.init(
            path: .init(sourceId: sourceID.uuidString.lowercased()),
            headers: .init(troveSourceInstallationID: setup.localID.uuidString.lowercased(), troveSourceCredential: credential),
            body: .json(.init(omissions: attempts.map(\.submission)))
        ))
        let failure: OmissionResponse
        switch response {
        case .ok(let value):
            return try omissionResponses(value.body.json, for: attempts)
        case .badRequest: failure = .status(400)
        case .unauthorized, .undocumented(statusCode: 401, _): try requireAuthentication()
        case .forbidden: failure = .status(403)
        case .notFound: failure = .status(404)
        case .conflict(let conflict):
            failure = try conflict.body.applicationProblemJson.reportsInactiveInstallation ? .inactiveInstallation : .status(409)
        case .internalServerError: failure = .status(500)
        case let .undocumented(code, payload): failure = .status(code, retryAfter: retryAfter(payload.headerFields[.retryAfter]))
        }
        return Array(repeating: failure, count: attempts.count)
    }

    private func omissionResponses(
        _ results: [CollectionOmissionOutcome], for attempts: [EventDeliveryJournal.OmissionAttempt]
    ) throws -> [OmissionResponse] {
        if results.contains(where: { if case .refused(let problem) = $0 { problem.status == 401 } else { false } }) {
            try requireAuthentication()
        }
        guard results.count == attempts.count else { throw BatchError.invalidResponse }
        return zip(attempts, results).map { attempt, result in
            switch result {
            case .retained(let receipt):
                guard receipt.retainedConsentIds != nil, receipt.closedConsentIds != nil else {
                    return .unconfirmed
                }
                return .receipt(receipt)
            case .refused(let problem):
                guard (400...599).contains(problem.status) else {
                    return .unconfirmed
                }
                if problem.status == 410 {
                    let expected = attempt.submission.closureBinding(sourceID: attempt.sourceID)
                    return problem.closureProof == .omission(expected) ? .allTargetsClosed : .unconfirmed
                }
                return problem.reportsInactiveInstallation ? .inactiveInstallation : .status(problem.status)
            case .unconfirmed:
                return .unconfirmed
            }
        }
    }

    private func retryOmission(_ attempt: EventDeliveryJournal.OmissionAttempt, notBefore serverDeadline: Date?) async throws {
        let ceiling = min(300, 5 * pow(2, Double(min(attempt.attemptCount - 1, 6))))
        let deadline = max(now().addingTimeInterval(Double.random(in: ceiling * 0.8...ceiling)), serverDeadline ?? .distantPast)
        try await journal.deferOmission(attempt.queueID, until: deadline)
    }
}
