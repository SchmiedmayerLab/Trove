// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import CTroveDeliverySQLite
import Foundation


extension DeliveryJournalSchema {
    private static let omissionRows = "SELECT id, source_id, content, content_sha256 FROM collection_omission"

    private static func omissionIdentity(_ row: OpaquePointer) throws -> (evidenceID: UUID, queueID: UUID) {
        let queueID = try EventDeliveryJournal.identifier(row, 0)
        let sourceID = try EventDeliveryJournal.identifier(row, 1)
        let omission = try CollectionOmission(journalBytes: DeliverySQLite.blob(row, 2), sha256: DeliverySQLite.text(row, 3))
        return (try omission.submissionID(sourceID: sourceID), queueID)
    }

    static func preserveLegacyOmissionIdentities(_ database: DeliverySQLite) throws {
        let identities = try database.query(omissionRows + " WHERE attempt_count > 0", read: omissionIdentity)
        for (evidenceID, queueID) in identities {
            try database.execute(
                "INSERT INTO legacy_omission_identity (evidence_id, submission_id) VALUES (?, ?)",
                [.text(evidenceID.uuidString.lowercased()), .text(queueID.uuidString.lowercased())]
            )
        }
    }

    static func fenceOmissionOnlyClient(_ database: DeliverySQLite) throws {
        // A format-23 reader consults collection_state alone and cannot see a stop in
        // collection_stop. Its checkpoint validation uses this same view before staging.
        try database.execute("ALTER TABLE collection_state RENAME TO retained_collection_state")
        try database.execute("""
            CREATE VIEW collection_state AS SELECT id, revision, content
            FROM retained_collection_state WHERE trove_current_journal() = 1
            """)
        try database.execute("""
            CREATE TRIGGER store_collection_state INSTEAD OF INSERT ON collection_state BEGIN
                SELECT trove_current_journal();
                INSERT OR REPLACE INTO retained_collection_state(id, revision, content) VALUES (NEW.id, NEW.revision, NEW.content);
            END
            """)
        // Already-open format-23 clients use a queue UUID on the wire. Their staging transaction
        // or pre-network increment must fail before they can submit another row under that ID.
        for (name, operation) in [("stage", "INSERT"), ("attempt", "UPDATE OF attempt_count")] {
            try database.execute("""
                CREATE TRIGGER omission_writer_\(name) BEFORE \(operation) ON collection_omission
                BEGIN SELECT trove_current_journal(); END
                """)
        }
    }

    private static func validateLegacyIdentifiers(_ database: DeliverySQLite) throws {
        // Other source and query references are checked by their foreign keys. These are the
        // retained UUIDs used directly for lookups, revision fences and receipt recovery.
        _ = try database.query("""
            SELECT id FROM acquisition_query UNION ALL SELECT checkpoint_revision FROM acquisition_query
            UNION ALL SELECT revision FROM collection_state UNION ALL SELECT id FROM delivery
            UNION ALL SELECT id FROM recording_file UNION ALL SELECT record_id FROM deletion_detection
            UNION ALL SELECT record_id FROM healthkit_record_conversion UNION ALL SELECT source_record_id FROM sensorkit_recording_slice
            """) { row in
            let id = try EventDeliveryJournal.identifier(row, 0)
            guard try DeliverySQLite.text(row, 0) == id.uuidString.lowercased() else { throw DeliveryJournalError.corruptJournal }
        }
    }

    static func validateFormat23(_ database: DeliverySQLite, scope: DeliveryScope, omissionOnly: Bool) throws {
        guard try database.query("SELECT 1 FROM pragma_foreign_key_check LIMIT 1", read: { _ in 1 }).isEmpty else {
            throw DeliveryJournalError.corruptJournal
        }
        try validateLegacyIdentifiers(database)
        _ = try EventDeliveryJournal.readCollectionState(in: database, scope: scope, omissionOnly: omissionOnly)
        if omissionOnly {
            _ = try database.query(omissionRows) { row in
                let (_, id) = try omissionIdentity(row)
                guard try DeliverySQLite.text(row, 0) == id.uuidString.lowercased() else { throw DeliveryJournalError.corruptJournal }
            }
        } else {
            _ = try database.query("SELECT content FROM collection_stop WHERE id = 1") { row in
                let bytes = try DeliverySQLite.blob(row, 0)
                let history = bytes.dropFirst(37)
                if let padding = history.firstIndex(of: 0), history[padding...].contains(where: { $0 != 0 }) {
                    throw DeliveryJournalError.corruptJournal
                }
                if bytes.prefix(36).allSatisfy({ $0 == 0 }), bytes.dropFirst(36).contains(where: { $0 != 0 }) {
                    throw DeliveryJournalError.corruptJournal
                }
            }
            _ = try database.query("SELECT task_id, enrollment_id, content FROM task_session") { statement in
                let enrollment = try EventDeliveryJournal.identifier(statement, 1)
                guard try DeliverySQLite.text(statement, 1) == enrollment.uuidString.lowercased() else { throw DeliveryJournalError.corruptJournal }
                do {
                    _ = try EventDeliveryJournal.decodeRetainedTaskSession(
                        DeliverySQLite.blob(statement, 2), id: DeliverySQLite.text(statement, 0), enrollment: enrollment
                    )
                } catch {
                    throw DeliveryJournalError.corruptJournal
                }
            }
        }
    }
}
