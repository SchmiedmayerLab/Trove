//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import CTroveDeliverySQLite
import Foundation


extension DeliveryJournal where Contract == TroveDeliveryContract {
    /// Retained coverage is not removed when a study withdraws or its collection window changes, except for a slice that
    /// was never sent and that its consent no longer covers completely.
    public func sensorKitRecordingSlices(
        sourceID: UUID, sourceTypeIdentifier: String, deviceProductType: String, coordinate: String
    ) throws -> [SensorKitRecordingSlice] {
        try requireSensorKitSource(sourceID)
        return try database.query("""
            SELECT s.row_start, s.row_end, s.source_record_id, s.sha256
            FROM sensorkit_recording_slice s JOIN sensorkit_batch_evidence b ON b.id = s.batch_id
            WHERE b.source_id = ? AND b.source_type_identifier = ? AND b.device_product_type = ? AND b.coordinate = ?
            ORDER BY s.row_start
            """, [
                .text(sourceID.uuidString.lowercased()), .text(sourceTypeIdentifier), .text(deviceProductType), .text(coordinate)
            ]) { statement in
                guard let id = try UUID(uuidString: DeliverySQLite.text(statement, 2)) else { throw JournalError.corruptJournal }
                return try SensorKitRecordingSlice(
                    rows: Int(sqlite3_column_int64(statement, 0))..<Int(sqlite3_column_int64(statement, 1)),
                    sourceRecordID: id,
                    contentDigest: DeliverySQLite.blob(statement, 3)
                )
        }
    }

    /// `deliveries` holds the delivery of each SensorKit record.
    func retainSensorKitRecordingSlices(
        _ slices: [SensorKitRecordingSlice], deliveries: [UUID: UUID], sourceID: UUID, evidence: SensorKitBatchEvidence
    ) throws {
        guard slices.count <= limits.maximumRecordingFiles else { throw JournalError.capacityExceeded }
        let batchID = try sensorKitEvidencePosition(
            sourceID: sourceID,
            sourceTypeIdentifier: evidence.sourceTypeIdentifier,
            deviceProductType: evidence.deviceProductType,
            coordinate: evidence.coordinate
        )
        for slice in slices {
            guard let delivery = deliveries[slice.sourceRecordID] else { throw JournalError.eventIdentityMismatch }
            let overlapping = try database.query("""
                SELECT row_start, row_end, source_record_id, sha256 FROM sensorkit_recording_slice
                WHERE batch_id = ? AND row_start < ? AND row_end > ?
                """, [.integer(batchID), .integer(Int64(slice.rows.upperBound)), .integer(Int64(slice.rows.lowerBound))]) { statement in
                    try SensorKitRecordingSlice(
                        rows: Int(sqlite3_column_int64(statement, 0))..<Int(sqlite3_column_int64(statement, 1)),
                        sourceRecordID: Self.identifier(statement, 2),
                        contentDigest: DeliverySQLite.blob(statement, 3)
                    )
            }
            if !overlapping.isEmpty {
                guard overlapping == [slice] else { throw JournalError.eventIdentityMismatch }
                // A second delivery carries the same rows, so the end of the first one does not free them.
                try database.execute(
                    "UPDATE sensorkit_recording_slice SET delivery_id = NULL WHERE source_record_id = ? AND delivery_id != ?",
                    [.text(slice.sourceRecordID.uuidString.lowercased()), .text(delivery.uuidString.lowercased())]
                )
                continue
            }
            try database.execute("""
                INSERT INTO sensorkit_recording_slice(batch_id, row_start, row_end, source_record_id, sha256, delivery_id)
                VALUES (?, ?, ?, ?, ?, ?)
                """, [
                    .integer(batchID), .integer(Int64(slice.rows.lowerBound)), .integer(Int64(slice.rows.upperBound)),
                    .text(slice.sourceRecordID.uuidString.lowercased()), .blob(slice.contentDigest),
                    .text(delivery.uuidString.lowercased())
                ])
        }
    }

    /// Frees the rows of removed deliveries that were never sent. The batch counts as unread for the ended consents, so a
    /// replay cuts these rows again at the new window boundary.
    func forgetSensorKitRecordingSlices(of deliveries: [UUID], endedConsents: Set<UUID>) throws {
        let identifiers = String(decoding: try JSONEncoder().encode(deliveries.map { $0.uuidString.lowercased() }), as: UTF8.self)
        let consents = String(decoding: try JSONEncoder().encode(endedConsents.map(\.uuidString)), as: UTF8.self)
        try database.execute("""
            UPDATE sensorkit_batch_evidence SET staged_consents = CAST((
                SELECT json_group_array(value) FROM json_each(CAST(staged_consents AS TEXT))
                WHERE value NOT IN (SELECT value FROM json_each(?))
            ) AS BLOB)
            WHERE id IN (SELECT batch_id FROM sensorkit_recording_slice WHERE delivery_id IN (SELECT value FROM json_each(?)))
            """, [.text(consents), .text(identifiers)])
        try database.execute(
            "DELETE FROM sensorkit_recording_slice WHERE delivery_id IN (SELECT value FROM json_each(?))", [.text(identifiers)]
        )
    }
}
