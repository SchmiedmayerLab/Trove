// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import TroveAPITypes


extension DeliveryJournal where Contract == TroveDeliveryContract {
    /// Whether the server confirmed custody of these exact record bytes, for any targets. It then holds their recordings.
    func isAccepted(_ attempt: Attempt) throws -> Bool {
        let metadata = Contract.metadata(for: attempt.commitment)
        return try !database.query("""
            SELECT id FROM delivery WHERE source_id = ? AND event_system = ? AND event_value = ? AND payload_digest = ?
                AND receipt IS NOT NULL LIMIT 1
            """, [
                .text(metadata.sourceID.uuidString.lowercased()), .text(metadata.eventSystem), .text(metadata.eventValue),
                .text(metadata.payloadSHA256)
            ]) { try Self.identifier($0, 0) }.isEmpty
    }

    func recordEventReceipt(_ receipt: Components.Schemas.EventReceipt, for id: UUID, fence: JournalSessionFence) throws {
        try fence.whileActive(or: EventDeliveryDrainer.DeliveryError.authenticationRequired) {
            try recordReceipt(receipt, for: id)
        }
    }

    /// Accepts closure evidence only for the exact submission and the installation that sent it.
    func recordCollectionClosure(
        _ problem: Components.Schemas.ProblemDetails, for submitted: Attempt, installationID: UUID, fence: JournalSessionFence
    ) throws -> Bool {
        try fence.whileActive(or: EventDeliveryDrainer.DeliveryError.authenticationRequired) {
            guard let binding = problem.confirmedEventClosure else {
                return false
            }
            return try retireIfClosed(submitted: submitted, installationID: installationID) {
                binding == $0.closureBinding(installationID: installationID)
            }
        }
    }

    /// Ends a record whose recording no open study can receive. Targets that remain open did not select the recording, so
    /// they do not cover the record. The transfer drainer matched the proof to the exact transfer.
    func recordTransferClosure(for submitted: Attempt, installationID: UUID, fence: JournalSessionFence) throws -> Bool {
        try fence.whileActive(or: EventDeliveryDrainer.DeliveryError.authenticationRequired) {
            try retireIfClosed(submitted: submitted, installationID: installationID) { _ in true }
        }
    }

    /// The server admits a record for its open studies alone when they cover it, so this proof also states that no
    /// remaining study can receive the record.
    private func retireIfClosed(
        submitted: Attempt, installationID: UUID, proves: (EventSubmissionCommitment) -> Bool
    ) throws -> Bool {
        try database.transaction {
            let id = submitted.deliveryID
            guard try receipt(for: id) == nil else {
                return false
            }
            let stored = try loadAttempt(id)
            let commitment = stored.commitment
            guard stored.bytes == submitted.bytes,
                  Contract.metadata(for: commitment) == Contract.metadata(for: submitted.commitment),
                  commitment.targetIntent.targets == submitted.commitment.targetIntent.targets,
                  !commitment.targetIntent.targets.isEmpty,
                  proves(commitment) else {
                return false
            }
            do {
                guard try activeSource(commitment.sourceID).localID == installationID else {
                    return false
                }
            } catch JournalError.sourceRevoked {
                return false
            }
            try retireUnsentRecord(id)
            return true
        }
    }

    /// Removes a record no study can receive. Its files are deleted by the next reclaim.
    func retireUnsentRecord(_ id: UUID) throws {
        let key: [DeliverySQLite.Value] = [.text(id.uuidString.lowercased())]
        try database.execute(
            "UPDATE recording_file SET state = 'retired', delivery_id = NULL WHERE delivery_id = ? AND state = 'attached'", key
        )
        try database.execute("DELETE FROM delivery WHERE id = ? AND receipt IS NULL", key)
    }
}
