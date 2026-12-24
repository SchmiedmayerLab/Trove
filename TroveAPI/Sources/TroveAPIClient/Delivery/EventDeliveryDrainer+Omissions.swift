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


extension EventDeliveryDrainer {
    private enum OmissionResponse {
        case inactiveInstallation
        case receipt(Components.Schemas.CollectionOmissionReceipt)
        case allTargetsClosed
        case unconfirmed
        case status(Int, retryAfter: Date? = nil)
    }

    /// Uploads ready target sets in batches with distinct submission IDs, so each receipt identifies one attempted set.
    func reportOmissions() async throws {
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
        } catch BatchError.refused {
            for attempt in attempts { try await reportOmissions([attempt], sourceID: sourceID) }
            return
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

    // swiftlint:disable:next cyclomatic_complexity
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
        case .contentTooLarge: failure = .status(413)
        case .internalServerError: failure = .status(500)
        case let .undocumented(code, payload): failure = .status(code, retryAfter: RetryAfter.deadline(payload.headerFields[.retryAfter], now: now()))
        }
        if attempts.count > 1, case .status(let code, _) = failure, BatchError.refuses(code) {
            throw BatchError.refused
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
                return .receipt(receipt)
            case .refused(let problem):
                guard (400...599).contains(problem.status) else {
                    return .unconfirmed
                }
                if problem.status == 410 {
                    let expected = attempt.submission.closureBinding(sourceID: attempt.sourceID)
                    return problem.closureProof == .omission(expected) ? .allTargetsClosed : .unconfirmed
                }
                if problem.reportsInactiveInstallation {
                    return .inactiveInstallation
                }
                return .status(problem.status, retryAfter: RetryAfter.deadline(problem.retryAfter.map(String.init), now: now()))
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
