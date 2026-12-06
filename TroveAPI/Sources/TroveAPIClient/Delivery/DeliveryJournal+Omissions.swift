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


extension DeliveryJournal where Contract == TroveDeliveryContract {
    /// A retained omission awaiting upload; prepared before any network request.
    public struct OmissionAttempt: Sendable {
        /// Local queue row for this exact target set. Separate rows protect target expansions during upload.
        public let queueID: UUID
        /// Local queue row identifier.
        public var id: UUID { queueID }
        public let sourceID: UUID
        public let omission: CollectionOmission
        public let attemptCount: Int
        /// Wire identity used to submit and verify retention of this omission.
        public let submissionID: UUID

        /// The exact request member for this attempt.
        public var submission: Components.Schemas.CollectionOmission { omission.submission(id: submissionID) }
    }

    public enum OmissionStatus: Sendable, Equatable {
        case pending
        case waiting(until: Date)
        case blocked(BlockReason)
        /// The attempt left the queue after server retention or confirmed collection closure.
        case reported
    }

    /// Stages immutable target sets with the cursor. Upload identity is resolved separately from the queue row.
    func insertOmissions(_ omissions: [CollectionOmission], sourceID: UUID) throws {
        for omission in omissions {
            let bytes = try omission.canonicalBytes
            let digest = bytes.sha256Hex
            let existing = try database.query(
                "SELECT id FROM collection_omission WHERE source_id = ? AND content_sha256 = ?",
                [.text(sourceID.uuidString.lowercased()), .text(digest)]
            ) { try Self.identifier($0, 0) }
            guard existing.isEmpty else { continue }
            let count = try database.query("SELECT count(*) FROM collection_omission") { sqlite3_column_int64($0, 0) }
            guard let count = count.first, count < limits.maximumOmissions else { throw JournalError.capacityExceeded }
            try database.execute(
                "INSERT INTO collection_omission(id, source_id, content, content_sha256) VALUES (?, ?, ?, ?)",
                [.text(UUID().uuidString.lowercased()), .text(sourceID.uuidString.lowercased()), .blob(bytes), .text(digest)]
            )
        }
        try checkByteLimit()
    }

    /// Ready omissions in insertion order, without blocked or deferred entries.
    public func readyOmissionIDs(at now: Date, limit: Int = 128) throws -> [UUID] {
        guard (1...128).contains(limit), now.timeIntervalSince1970.isFinite else { throw JournalError.invalidConfiguration }
        return try database.query(
            "SELECT id FROM collection_omission WHERE blocked IS NULL AND retry_after <= ? ORDER BY rowid LIMIT ?",
            [.real(now.timeIntervalSince1970), .integer(Int64(limit))]
        ) { try Self.identifier($0, 0) }
    }

    /// Retained omissions that are not yet reported, including blocked and deferred entries.
    public func pendingOmissionIDs(limit: Int = 128) throws -> [UUID] {
        guard (1...128).contains(limit) else { throw JournalError.invalidConfiguration }
        return try database.query("SELECT id FROM collection_omission ORDER BY rowid LIMIT ?", [.integer(Int64(limit))]) {
            try Self.identifier($0, 0)
        }
    }

    /// Counts the attempt before networking, like an event delivery attempt.
    public func prepareOmissionAttempt(_ id: UUID, at now: Date = .now) throws -> OmissionAttempt? {
        try Task.checkCancellation()
        return try database.transaction {
            let queueID = id.uuidString.lowercased()
            let rows = try database.query(
                """
                SELECT source_id, content, content_sha256, attempt_count
                FROM collection_omission WHERE id = ? AND blocked IS NULL AND retry_after <= ?
                """,
                [.text(queueID), .real(now.timeIntervalSince1970)]
            ) { statement in
                (
                    sourceID: try Self.identifier(statement, 0),
                    omission: try CollectionOmission(journalBytes: DeliverySQLite.blob(statement, 1), sha256: DeliverySQLite.text(statement, 2)),
                    attemptCount: min(Int(sqlite3_column_int64(statement, 3)) + 1, 1_000_000)
                )
            }
            guard let row = rows.first else {
                return nil
            }
            let evidenceID = try row.omission.submissionID(sourceID: row.sourceID)
            // Keep exact retries and reuse an unambiguous legacy ID. With several aliases, let the server
            // resolve the deterministic ID against retained evidence instead of guessing which alias was accepted.
            let legacyIDs = try database.query(
                """
                SELECT submission_id FROM legacy_omission_identity WHERE evidence_id = ?
                ORDER BY submission_id <> ?, submission_id LIMIT 2
                """,
                [.text(evidenceID.uuidString.lowercased()), .text(queueID)]
            ) { try Self.identifier($0, 0) }
            let legacyID = legacyIDs.first
            let submissionID = if let legacyID, legacyID == id || legacyIDs.count == 1 { legacyID } else { evidenceID }
            try database.execute(
                "UPDATE collection_omission SET attempt_count = ? WHERE id = ?", [.integer(Int64(row.attemptCount)), .text(queueID)]
            )
            return OmissionAttempt(
                queueID: id, sourceID: row.sourceID, omission: row.omission, attemptCount: row.attemptCount, submissionID: submissionID
            )
        }
    }

    /// Removes the local copy only when the server accounts for every consent in this attempt.
    public func recordOmissionReceipt(_ receipt: Components.Schemas.CollectionOmissionReceipt, for attempt: OmissionAttempt) throws {
        guard UUID(uuidString: receipt.omissionId) == attempt.submissionID, UUID(uuidString: receipt.sourceId) == attempt.sourceID,
              receipt.receivedAt.timeIntervalSinceReferenceDate.isFinite,
              let retained = receipt.retainedConsentIds, !retained.isEmpty, let closed = receipt.closedConsentIds,
              retained.count + closed.count == attempt.omission.consentIDs.count else {
            throw JournalError.receiptConflict
        }
        let retainedIDs = Set(retained.compactMap { UUID(uuidString: $0) })
        let closedIDs = Set(closed.compactMap { UUID(uuidString: $0) })
        guard retainedIDs.count == retained.count, closedIDs.count == closed.count,
              retainedIDs.isDisjoint(with: closedIDs),
              retainedIDs.union(closedIDs) == Set(attempt.omission.consentIDs) else {
            throw JournalError.receiptConflict
        }
        try removeOmissionAttempt(attempt)
    }

    func removeOmissionAttempt(_ attempt: OmissionAttempt) throws {
        try database.execute(
            "DELETE FROM collection_omission WHERE id = ? AND source_id = ?",
            [.text(attempt.queueID.uuidString.lowercased()), .text(attempt.sourceID.uuidString.lowercased())]
        )
    }

    /// Schedules retry for an unblocked queue entry.
    public func deferOmission(_ id: UUID, until deadline: Date) throws {
        guard (0...253_402_300_799).contains(deadline.timeIntervalSince1970) else { throw JournalError.invalidConfiguration }
        try database.execute(
            "UPDATE collection_omission SET retry_after = ? WHERE id = ? AND blocked IS NULL",
            [.real(deadline.timeIntervalSince1970), .text(id.uuidString.lowercased())]
        )
    }

    /// Stops automatic retries and keeps the entry, as a refused event delivery is kept.
    public func blockOmission(_ id: UUID, reason: BlockReason) throws {
        if case .rejected(let code) = reason, !(100...599).contains(code) { throw JournalError.invalidConfiguration }
        try database.execute(
            "UPDATE collection_omission SET blocked = ?, retry_after = 0 WHERE id = ?",
            [.blob(try JSONEncoder().encode(reason)), .text(id.uuidString.lowercased())]
        )
    }

    /// Returns the current queue state of one local entry.
    public func omissionStatus(for id: UUID) throws -> OmissionStatus {
        let rows = try database.query(
            "SELECT blocked, retry_after FROM collection_omission WHERE id = ?", [.text(id.uuidString.lowercased())]
        ) { statement -> OmissionStatus in
            if sqlite3_column_type(statement, 0) != SQLITE_NULL {
                return .blocked(try JSONDecoder().decode(BlockReason.self, from: DeliverySQLite.blob(statement, 0)))
            }
            let deadline = sqlite3_column_double(statement, 1)
            guard deadline.isFinite else { throw JournalError.corruptJournal }
            return deadline == 0 ? .pending : .waiting(until: Date(timeIntervalSince1970: deadline))
        }
        return rows.first ?? .reported
    }

    /// Whether any retained omission was refused and is kept for inspection.
    public func hasBlockedOmissions() throws -> Bool {
        try database.query("SELECT EXISTS (SELECT 1 FROM collection_omission WHERE blocked IS NOT NULL)") { sqlite3_column_int64($0, 0) } == [1]
    }

    /// The retained content of one omission, for inspection.
    public func omission(_ id: UUID) throws -> CollectionOmission? {
        try database.query("SELECT content FROM collection_omission WHERE id = ?", [.text(id.uuidString.lowercased())]) {
            try JSONDecoder().decode(CollectionOmission.self, from: DeliverySQLite.blob($0, 0))
        }
        .first
    }
}
