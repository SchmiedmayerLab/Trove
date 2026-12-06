// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import SQLKit


/// Projects a terminal outcome from its receipt or excusal while retaining the original assignment.
enum TaskOutcomeProjection {
    static let joins: SQLQueryString = """
        LEFT JOIN task_completions c ON c.task_id = t.id
        LEFT JOIN task_failures f ON f.task_id = t.id
        LEFT JOIN task_excusals x ON x.task_id = t.id
        """
    static let version: SQLQueryString = "COALESCE(c.version, f.version, x.version)"
    static let count: SQLQueryString = """
        ((CASE WHEN c.id IS NULL THEN 0 ELSE 1 END) + (CASE WHEN f.id IS NULL THEN 0 ELSE 1 END)
            + (CASE WHEN x.id IS NULL THEN 0 ELSE 1 END))
        """
    static let columns: SQLQueryString = """
        \(version) AS outcome_version, \(count) AS outcome_count, c.id AS completion_id, f.id AS failure_id, x.id AS excusal_id
        """

    static var conflictingEvidence: ServerError {
        .internalServerError("Task occurrence has conflicting terminal outcomes")
    }

    static func requireUnambiguous(in scope: SQLQueryString, on sql: any SQLDatabase) async throws {
        guard try await sql.raw("SELECT t.id \(scope) AND \(count) > 1 LIMIT 1").all().isEmpty else {
            throw conflictingEvidence
        }
    }

    /// The caller chooses the visible version. An older watermark can still see the original assignment.
    static func item(from row: any SQLRow, at version: Int64, coalescingAssignment: Bool = false) throws -> TaskOccurrenceStore.Item {
        guard try row.decode(column: "outcome_count", as: Int.self) <= 1 else { throw conflictingEvidence }
        let stored = try TaskOccurrenceStore.decode(row.decode(column: "projection", as: String.self))
        let outcomeVersion = try row.decode(column: "outcome_version", as: Int64?.self)
        if !coalescingAssignment, version == stored.version, stored.state == .assigned, outcomeVersion.map({ $0 > version }) ?? true {
            return stored
        }
        guard outcomeVersion == version, version >= stored.version else {
            throw ServerError.internalServerError("Task outcome version is inconsistent")
        }
        var item = stored
        item.version = version
        item.statusReason = nil
        item.resultReferences = []
        if let completion = try row.decode(column: "completion_id", as: UUID?.self) {
            item.state = .completed
            item.resultReferences = [completion.uuidString.lowercased()]
        } else if try row.decode(column: "failure_id", as: UUID?.self) != nil {
            item.state = .failed
        } else if try row.decode(column: "excusal_id", as: UUID?.self) != nil {
            item.state = .cancelled
            item.statusReason = .excused
        } else {
            throw ServerError.internalServerError("Task outcome is missing")
        }
        // Older writers saved the terminal state in place of the assignment. Accept it only if the receipt agrees.
        guard (!coalescingAssignment && stored.state == .assigned && version > stored.version)
            || (version == stored.version && item == stored) else {
            throw ServerError.internalServerError("Stored task projection disagrees with its terminal outcome")
        }
        return item
    }
}
