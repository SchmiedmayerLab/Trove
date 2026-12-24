//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import CTroveDeliverySQLite
import Foundation
import TroveAPITypes


/// The server refuses every record that targets a withdrawn enrollment, permanently and as a whole.
extension DeliveryJournal where Contract == TroveDeliveryContract {
    private struct WithdrawnRecord {
        let id: UUID
        let targets: [EventTargetIntent.Target]
        let wasAttempted: Bool
        let blocked: BlockReason?
    }

    private static var withdrawnConsents: String { "SELECT consent_id FROM withdrawn_consent" }

    private static func blockReason(_ statement: OpaquePointer, _ column: Int32) throws -> BlockReason? {
        guard sqlite3_column_type(statement, column) != SQLITE_NULL else {
            return nil
        }
        return try JSONDecoder().decode(BlockReason.self, from: DeliverySQLite.blob(statement, column))
    }

    /// Call this only for enrollments whose withdrawal the server stated, with the state read before their plans are replaced.
    func confirmWithdrawals(of enrollments: Set<UUID>, state: ParticipantCollectionState) throws {
        guard state.scope == scope else { throw JournalError.wrongScope }
        try database.transaction {
            for consent in state.consentIDs(of: enrollments) {
                try database.execute(
                    "INSERT OR IGNORE INTO withdrawn_consent(consent_id) VALUES (?)", [.text(consent.uuidString.lowercased())]
                )
            }
            try applyConfirmedWithdrawals()
        }
        try reclaimRetiredFiles()
    }

    /// Removes unsent records and omissions queued only for enrollments with a confirmed withdrawal. One that another
    /// enrollment can receive completely stays and is sent for that enrollment alone.
    public func removeWithdrawnRecords() throws {
        try database.transaction { try applyConfirmedWithdrawals() }
        try reclaimRetiredFiles()
    }

    /// Without another enrollment nothing is staged again, so the files are deleted here instead of with the next page.
    private func reclaimRetiredFiles() throws {
        let limit = 128
        while try reclaimRecordingFiles(limit: limit, includingReserved: false) == limit {}
    }

    private func applyConfirmedWithdrawals() throws {
        let withdrawn = Set(try database.query(Self.withdrawnConsents) { try Self.identifier($0, 0) })
        guard !withdrawn.isEmpty else {
            return
        }
        for record in try withdrawnRecords() {
            let remaining = record.targets.filter { !withdrawn.contains($0.consentID) }
            if remaining.isEmpty {
                try retireUnsentRecord(record.id)
            } else if canChangeTargets(record) {
                try retarget(record, to: remaining)
            }
        }
        try removeWithdrawnOmissions(withdrawn)
    }

    private func withdrawnRecords() throws -> [WithdrawnRecord] {
        try database.query("""
            SELECT id, targets, attempt_count, blocked FROM delivery
            WHERE receipt IS NULL AND EXISTS (
                SELECT 1 FROM json_each(CAST(delivery.targets AS TEXT)) target
                WHERE json_extract(target.value, '$.consentId') IN (\(Self.withdrawnConsents))
            ) ORDER BY rowid
            """) { statement in
                WithdrawnRecord(
                    id: try Self.identifier(statement, 0),
                    targets: try JSONDecoder().decode([EventTargetIntent.Target].self, from: DeliverySQLite.blob(statement, 1)),
                    wasAttempted: sqlite3_column_int64(statement, 2) > 0,
                    blocked: try Self.blockReason(statement, 3)
                )
        }
    }

    /// A record that was sent without an answer can already be retained for every original target. Its next attempt
    /// looks up that receipt first, which the server also discloses after a withdrawal. A blocked record was answered;
    /// it loses the withdrawn target and stays blocked, except after a 403, which the withdrawal explains.
    private func canChangeTargets(_ record: WithdrawnRecord) -> Bool {
        record.blocked != nil || !record.wasAttempted
    }

    /// The server admits a record only when its targets cover every output. Every target of a HealthKit record covers it
    /// completely; a route is a record of its own. A study requests a SensorKit summary and its recording together, but
    /// their windows can end at different times. A record whose remaining targets cover only one of them is removed.
    private func retarget(_ record: WithdrawnRecord, to targets: [EventTargetIntent.Target]) throws {
        guard Set(targets.flatMap(\.outputFullURLs)) == Set(record.targets.flatMap(\.outputFullURLs)) else {
            try retireUnsentRecord(record.id)
            return
        }
        let attempt = try loadAttempt(record.id)
        let transfers = try attempt.recordings.compactMap { try recordingTransfer(for: $0.id) }
        let commitment = try Contract.commitment(sourceID: attempt.commitment.sourceID, originalBytes: attempt.bytes, targets: targets)
        let metadata = Contract.metadata(for: commitment)
        let duplicate = try database.query("""
            SELECT id FROM delivery
            WHERE source_id = ? AND event_system = ? AND event_value = ? AND payload_digest = ? AND target_digest = ?
            """, [
                .text(metadata.sourceID.uuidString.lowercased()), .text(metadata.eventSystem), .text(metadata.eventValue),
                .text(metadata.payloadSHA256), .text(metadata.targetSHA256)
            ]) { try Self.identifier($0, 0) }
        guard duplicate.isEmpty else {
            // The same record is already queued or delivered for exactly the remaining enrollments.
            try retireUnsentRecord(record.id)
            return
        }
        try database.execute(
            "UPDATE delivery SET targets = ?, target_digest = ? WHERE id = ?",
            [.blob(Contract.serializedTargets(for: commitment)), .text(metadata.targetSHA256), .text(record.id.uuidString.lowercased())]
        )
        if record.blocked == .rejected(statusCode: 403) {
            // The attempt count stays, so the next attempt asks for a receipt before it sends the record again.
            try database.execute(
                "UPDATE delivery SET blocked = NULL, retry_after = 0 WHERE id = ?", [.text(record.id.uuidString.lowercased())]
            )
        }
        for transfer in transfers {
            try retarget(transfer, to: Set(targets.map(\.consentID)))
        }
    }

    /// The server binds a transfer to its exact declaration, so the changed one gets a new identity and uploads again.
    private func retarget(_ transfer: DeliveryRecordingTransfer, to consents: Set<UUID>) throws {
        var declaration = transfer.commitment.declaration
        declaration.targets.removeAll { target in UUID(uuidString: target.consentId).map(consents.contains) != true }
        let commitment = try RecordingTransferCommitment(declaration)
        try database.execute("""
            UPDATE recording_transfer SET transfer_id = ?, declaration = ?, declaration_sha256 = ?, registration = NULL, receipt = NULL
            WHERE recording_id = ?
            """, [
                .text(UUID().uuidString.lowercased()), .blob(commitment.serialized), .text(commitment.sha256),
                .text(transfer.recordingID.uuidString.lowercased())
            ])
    }

    /// An omission keeps one upload identity for every set of consents, so its targets can always change.
    private func removeWithdrawnOmissions(_ withdrawn: Set<UUID>) throws {
        let rows = try database.query("SELECT id, source_id, content, content_sha256, blocked FROM collection_omission") { statement in
            (
                id: try DeliverySQLite.text(statement, 0),
                source: try DeliverySQLite.text(statement, 1),
                omission: try CollectionOmission(journalBytes: DeliverySQLite.blob(statement, 2), sha256: DeliverySQLite.text(statement, 3)),
                blocked: try Self.blockReason(statement, 4)
            )
        }
        for row in rows where !withdrawn.isDisjoint(with: row.omission.consentIDs) {
            let remaining = row.omission.consentIDs.filter { !withdrawn.contains($0) }
            guard !remaining.isEmpty else {
                try database.execute("DELETE FROM collection_omission WHERE id = ?", [.text(row.id)])
                continue
            }
            let bytes = try row.omission.targeting(remaining).canonicalBytes
            let digest = bytes.sha256Hex
            let duplicate = try database.query(
                "SELECT id FROM collection_omission WHERE source_id = ? AND content_sha256 = ?", [.text(row.source), .text(digest)]
            ) { try DeliverySQLite.text($0, 0) }
            guard duplicate.isEmpty else {
                try database.execute("DELETE FROM collection_omission WHERE id = ?", [.text(row.id)])
                continue
            }
            try database.execute(
                "UPDATE collection_omission SET content = ?, content_sha256 = ? WHERE id = ?", [.blob(bytes), .text(digest), .text(row.id)]
            )
            if row.blocked == .rejected(statusCode: 403) {
                try database.execute(
                    "UPDATE collection_omission SET blocked = NULL, retry_after = 0, attempt_count = 0 WHERE id = ?", [.text(row.id)]
                )
            }
        }
    }
}
