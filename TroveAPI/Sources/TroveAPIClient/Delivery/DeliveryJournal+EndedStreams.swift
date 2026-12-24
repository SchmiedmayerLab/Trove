//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import CTroveDeliverySQLite
import Foundation


/// A stream whose last accepted window ended changes rarely. It is read once a day, again after an app update,
/// and whenever the participant starts a sync.
/// A stream without access is not read, so its first read follows the permission directly.
extension DeliveryJournal where Contract == TroveDeliveryContract {
    private static var endedStreamInterval: TimeInterval { 24 * 60 * 60 }

    /// Whether this app build has not read the ended stream to its end within the last day.
    public func isEndedStreamDue(_ stream: String, sourceID: UUID, application: String, at now: Date = .now) throws -> Bool {
        let reads = try database.query(
            "SELECT read_at FROM ended_stream_read WHERE source_id = ? AND stream = ? AND application = ?",
            [.text(sourceID.uuidString.lowercased()), .text(stream), .text(application)]
        ) { sqlite3_column_double($0, 0) }
        guard let last = reads.first else {
            return true
        }
        // A clock that was set back must not postpone the next read.
        return !(0..<Self.endedStreamInterval).contains(now.timeIntervalSince1970 - last)
    }

    /// Call this after the stream was read to its end, never after an interrupted read.
    public func recordEndedStreamRead(_ stream: String, sourceID: UUID, application: String, at now: Date = .now) throws {
        try database.execute(
            """
            INSERT INTO ended_stream_read(source_id, stream, application, read_at) VALUES (?, ?, ?, ?)
            ON CONFLICT(source_id, stream) DO UPDATE SET application = excluded.application, read_at = excluded.read_at
            """,
            [.text(sourceID.uuidString.lowercased()), .text(stream), .text(application), .real(now.timeIntervalSince1970)]
        )
    }
}
