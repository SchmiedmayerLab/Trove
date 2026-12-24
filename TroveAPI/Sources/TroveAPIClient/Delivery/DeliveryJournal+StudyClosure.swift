// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import TroveAPITypes


extension DeliveryJournal where Contract == TroveDeliveryContract {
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
            try retireIfClosed(problem, submitted: submitted, installationID: installationID)
        }
    }

    private func retireIfClosed(_ problem: Components.Schemas.ProblemDetails, submitted: Attempt, installationID: UUID) throws -> Bool {
        try database.transaction {
            let id = submitted.deliveryID
            guard let binding = problem.confirmedEventClosure, try receipt(for: id) == nil else {
                return false
            }
            let stored = try loadAttempt(id)
            let commitment = stored.commitment
            guard stored.bytes == submitted.bytes,
                  Contract.metadata(for: commitment) == Contract.metadata(for: submitted.commitment),
                  commitment.targetIntent.targets == submitted.commitment.targetIntent.targets,
                  !commitment.targetIntent.targets.isEmpty,
                  binding == commitment.closureBinding(installationID: installationID) else {
                return false
            }
            do {
                guard try activeSource(commitment.sourceID).localID == installationID else {
                    return false
                }
            } catch JournalError.sourceRevoked {
                return false
            }
            try retireClosedStudyRecord(id)
            return true
        }
    }

    private func retireClosedStudyRecord(_ id: UUID) throws {
        let key: [DeliverySQLite.Value] = [.text(id.uuidString.lowercased())]
        try database.execute(
            "UPDATE recording_file SET state = 'retired', delivery_id = NULL WHERE delivery_id = ? AND state = 'attached'", key
        )
        try database.execute("DELETE FROM delivery WHERE id = ? AND receipt IS NULL", key)
    }
}
