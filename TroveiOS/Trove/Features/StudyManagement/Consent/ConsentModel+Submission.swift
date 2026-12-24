//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import TroveAPIClient


extension ConsentModel {
    /// The result of one attempt to send a retained submission.
    struct SubmissionOutcome {
        let phase: Phase
        var failure: ConsentFailure?
        var receipt: Components.Schemas.ConsentRecordResponse?
        /// The seconds until the next attempt when the submission has to wait.
        var delay: TimeInterval?

        /// Whether the server answered for good and the retained submission was removed.
        var isResolved: Bool { phase == .accepted || phase == .reviewRequired }
    }

    /// Sends the submission and removes it once the server accepted or refused it. Any other result keeps it.
    func outcome(of command: PendingConsentCommand, for owner: KeycloakSessionSnapshot) async -> SubmissionOutcome {
        do {
            // An answer of a task that started on the device before this consent needs a start before it on the server.
            if let delay = try await startedTaskDelay(before: command, for: owner) {
                return .init(phase: .waiting, delay: delay)
            }
            let record = try await send(command, for: owner)
            guard owner == session, command.validates(record) else { throw ConsentFailure.outcomeUnknown }
            try await resolve(command, receipt: record, for: owner)
            return .init(phase: .accepted, receipt: record)
        } catch {
            return await outcome(of: command, after: error as? ConsentFailure ?? .outcomeUnknown, for: owner)
        }
    }

    private func outcome(
        of command: PendingConsentCommand, after failure: ConsentFailure, for owner: KeycloakSessionSnapshot
    ) async -> SubmissionOutcome {
        let kept = SubmissionOutcome(phase: .retryRequired, failure: failure)
        guard owner == session else {
            return kept
        }
        switch failure {
        case .signInRequired:
            if let transport {
                try? transport.requireReauthentication(owner)
            } else {
                try? api.requireConsentReauthentication(for: owner)
            }
            return kept
        case .reviewRequired:
            // The 412 of the consent request follows the exact replay check, so the server holds no record of this submission.
            guard (try? await resolve(command, receipt: nil, for: owner)) != nil else {
                return .init(phase: .retryRequired, failure: .outcomeUnknown)
            }
            return .init(phase: .reviewRequired, failure: .reviewRequired)
        case _ where failure.isRefusal:
            // The records read after the refusal show whether an earlier attempt was accepted. Without one, the same
            // submission can never succeed, and keeping it would hold back the study's tasks for good.
            let record: Components.Schemas.ConsentRecordResponse?
            do {
                record = try await listReceipts(owner, command.evidence.enrollmentID.uuidString).first(where: command.validates)
            } catch let error as ConsentFailure where error.isRefusal {
                // The server shows this account no records of the enrollment, and asking again does not change that.
                record = nil
            } catch {
                return .init(phase: .retryRequired, failure: .outcomeUnknown)
            }
            guard owner == session, (try? await resolve(command, receipt: record, for: owner)) != nil else {
                return .init(phase: .retryRequired, failure: .outcomeUnknown)
            }
            return record == nil ? .init(phase: .reviewRequired, failure: failure) : .init(phase: .accepted, receipt: record)
        default:
            return kept
        }
    }
}
