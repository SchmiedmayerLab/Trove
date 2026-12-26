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


/// The server refuses every record that targets a withdrawn enrollment, or a consent that ended before the measurement,
/// permanently and as a whole.
extension DeliveryJournal where Contract == TroveDeliveryContract {
    private struct QueuedRecord {
        let id: UUID
        let targets: [EventTargetIntent.Target]
        let blocked: BlockReason?
        let selectedAt: Date?
    }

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
    func reclaimRetiredFiles() throws {
        let limit = 128
        while try reclaimRecordingFiles(limit: limit, includingReserved: false) == limit {}
    }

    private func applyConfirmedWithdrawals() throws {
        let withdrawn = Set(try database.query("SELECT consent_id FROM withdrawn_consent") { try Self.identifier($0, 0) })
        guard !withdrawn.isEmpty else {
            return
        }
        try removeTargets(of: withdrawn) { _, _ in true }
    }

    /// Removes the queued data that a consent no longer covers because a later one replaced it. A consent that covers the
    /// same time receives the data when its plan is read. The caller holds the transaction that ends the consents.
    func removeData(after ends: [UUID: Date]) throws {
        guard !ends.isEmpty else {
            return
        }
        let consents = Set(ends.keys)
        let retired = try removeTargets(of: consents) { consent, instant in
            ends[consent].map { end in instant.map { $0 >= end } ?? false } ?? false
        }
        try forgetSensorKitRecordingSlices(of: retired, endedConsents: consents)
    }

    /// Drops the listed consents from every unsent record and omission that `isRefused` for its measurement.
    /// Returns the records that no remaining consent can receive.
    @discardableResult
    private func removeTargets(of consents: Set<UUID>, where isRefused: (UUID, Date?) -> Bool) throws -> [UUID] {
        var retired: [UUID] = []
        for record in try queuedRecords(for: consents) {
            let remaining = record.targets.filter { !consents.contains($0.consentID) || !isRefused($0.consentID, record.selectedAt) }
            guard remaining.count < record.targets.count else {
                continue
            }
            // The server admits a record only when its targets cover every output. Every target of a HealthKit record covers
            // it completely; a route is a record of its own. A study requests a SensorKit summary and its recording
            // together, but their windows can end at different times.
            if Set(remaining.flatMap(\.outputFullURLs)) == Set(record.targets.flatMap(\.outputFullURLs)) {
                try retarget(record, to: remaining)
            } else {
                try retireUnsentRecord(record.id)
                retired.append(record.id)
            }
        }
        try removeOmissionTargets(where: { consents.contains($0) && isRefused($0, $1) })
        return retired
    }

    private func queuedRecords(for consents: Set<UUID>) throws -> [QueuedRecord] {
        let identifiers = try JSONEncoder().encode(consents.map { $0.uuidString.lowercased() })
        return try database.query("""
            SELECT id, targets, blocked, selected_at FROM delivery
            WHERE receipt IS NULL AND EXISTS (
                SELECT 1 FROM json_each(CAST(delivery.targets AS TEXT)) target
                WHERE json_extract(target.value, '$.consentId') IN (SELECT value FROM json_each(?))
            ) ORDER BY rowid
            """, [.text(String(decoding: identifiers, as: UTF8.self))]) { statement in
                QueuedRecord(
                    id: try Self.identifier(statement, 0),
                    targets: try JSONDecoder().decode([EventTargetIntent.Target].self, from: DeliverySQLite.blob(statement, 1)),
                    blocked: try Self.blockReason(statement, 2),
                    selectedAt: sqlite3_column_type(statement, 3) == SQLITE_NULL
                        ? nil : Date(timeIntervalSince1970: sqlite3_column_double(statement, 3))
                )
        }
    }

    /// A record that was already sent can change as well, because the server accepts it again for other targets.
    private func retarget(_ record: QueuedRecord, to targets: [EventTargetIntent.Target]) throws {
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
    private func removeOmissionTargets(where isRefused: (UUID, Date?) -> Bool) throws {
        let rows = try database.query("SELECT id, source_id, content, content_sha256, blocked FROM collection_omission") { statement in
            (
                id: try DeliverySQLite.text(statement, 0),
                source: try DeliverySQLite.text(statement, 1),
                omission: try CollectionOmission(journalBytes: DeliverySQLite.blob(statement, 2), sha256: DeliverySQLite.text(statement, 3)),
                blocked: try Self.blockReason(statement, 4)
            )
        }
        for row in rows {
            let remaining = row.omission.consentIDs.filter { !isRefused($0, row.omission.effectiveStart) }
            guard remaining.count < row.omission.consentIDs.count else {
                continue
            }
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
