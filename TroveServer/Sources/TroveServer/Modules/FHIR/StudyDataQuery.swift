//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Fluent
import Foundation
import SQLKit


/// Internal selection of exact granted outputs. These addresses do not authorize disclosure
/// of their containing records, related resources, participant identity, or other study context.
/// The disclosure service must authorize the caller, fence current authority, project permitted
/// fields and commit its audit intent before returning any data outside the server.
struct StudyDataQuery: Sendable {
    enum Versions: Sendable {
        case current
        case history
    }

    struct ObservationFilter: Sendable {
        struct Coding: Sendable {
            let system: String
            let code: String
        }

        var repository: SourceRepositoryKind?
        var coding: Coding?

        func predicate(on sql: any SQLDatabase) -> SQLQueryString {
            let collation = sql.dialect.name == "sqlite" ? "BINARY" : "C"
            var predicate: SQLQueryString = "n.resource_type = 'Observation'"
            if let repository {
                predicate = "\(predicate) AND s.repository_kind = \(bind: repository.rawValue)"
            }
            if let coding {
                predicate = """
                    \(predicate) AND f.code_system COLLATE \(ident: collation) = \(bind: coding.system)
                    AND f.code COLLATE \(ident: collation) = \(bind: coding.code)
                    """
            }
            return predicate
        }
    }

    struct Output: Codable, Sendable, Equatable {
        let nodeID: UUID
        let eventID: UUID
        let sourceID: UUID
        let enrollmentID: UUID
        let participantID: UUID
        let recordID: UUID
        let outputBindingID: UUID
        let fullURL: String
        let receivedAt: Date
        let isCurrent: Bool

        init(row: any SQLRow) throws {
            nodeID = try row.decode(column: "node_id", as: UUID.self)
            eventID = try row.decode(column: "event_id", as: UUID.self)
            sourceID = try row.decode(column: "source_id", as: UUID.self)
            enrollmentID = try row.decode(column: "enrollment_id", as: UUID.self)
            participantID = try row.decode(column: "participant_id", as: UUID.self)
            recordID = try row.decode(column: "record_id", as: UUID.self)
            outputBindingID = try row.decode(column: "output_binding_id", as: UUID.self)
            fullURL = try row.decode(column: "full_url", as: String.self)
            receivedAt = try row.decode(column: "received_at", as: Date.self)
            isCurrent = try row.decode(column: "is_current", as: Int.self) == 1
        }
    }

    struct Page: Sendable {
        let outputs: [Output]
        let nextBefore: UUID?
        let filter: ObservationFilter?

        init(outputs: [Output], nextBefore: UUID?, filter: ObservationFilter? = nil) {
            self.outputs = outputs
            self.nextBefore = nextBefore
            self.filter = filter
        }
    }

    static let maximumPageOutputs = 1024

    let database: any Database

    /// Live keyset pagination, not a frozen dataset. A cursor must still be eligible in this
    /// exact study/version view; withdrawal, retraction or supersession can require a fresh page.
    /// Newly attributed old events may also require restarting from the first page.
    /// Page limits count records; a complete workout is never split across pages.
    func page(
        studyID: UUID, versions: Versions = .current, before: UUID? = nil, limit: Int = 50, filter: ObservationFilter? = nil
    ) async throws -> Page {
        guard (1...100).contains(limit) else { throw ServerError.badRequest("Study data page limit must be between 1 and 100") }
        guard let sql = database as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
        let selected = filter?.predicate(on: sql) ?? "TRUE"
        var boundary: SQLQueryString = ""
        if let before {
            let anchor = try await sql.raw(Self.eligibleOutputs(
                studyID: studyID, versions: versions, on: sql, matching: "\(selected) AND n.id = \(bind: before)"
            ))
                .first()
            guard anchor != nil else { throw ServerError.badRequest("Invalid study data page cursor") }
            // Compare stored timestamps in SQL; converting the cursor timestamp to Date can lose precision.
            boundary = "AND (walk.received_at, walk.event_id) < (\(Self.position(ofEventWithNode: before)))"
        }
        // Walks the study's grants backward in page order, skipping withdrawn enrollments, and stops after
        // `limit + 1` events with eligible outputs. A page costs in proportion to the grants it passes, which includes
        // runs of retracted or superseded outputs, not to the study's eligible set. Grouping in the same query as the
        // ordering lets PostgreSQL group in index order instead of sorting every group first.
        let perEvent = Self.eligibleOutputs(
            studyID: studyID,
            versions: versions,
            on: sql,
            matching: "\(selected) AND g.received_at = walk.received_at AND g.event_id = walk.event_id"
        )
        let count: SQLQueryString = "(SELECT COUNT(*) FROM (\(perEvent)) outputs)"
        let groups = try await sql.raw("""
            SELECT walk.event_id, walk.received_at, \(count) AS output_count
            FROM study_data_grants walk
            JOIN enrollments listed ON listed.id = walk.enrollment_id AND listed.withdrawn_at IS NULL
            WHERE walk.study_id = \(bind: studyID) \(boundary)
            GROUP BY walk.received_at, walk.event_id HAVING \(count) > 0
            ORDER BY walk.received_at DESC, walk.event_id DESC LIMIT \(bind: limit + 1)
            """)
            .all()
        var eventIDs: [UUID] = [], outputCount = 0
        for group in groups.prefix(limit) {
            let count = try group.decode(column: "output_count", as: Int.self)
            guard (1...512).contains(count) else { throw StudyProjectionJSON.Failure.outputTooLarge }
            guard outputCount + count <= Self.maximumPageOutputs else { break }
            outputCount += count
            eventIDs.append(try group.decode(column: "event_id", as: UUID.self))
        }
        guard !eventIDs.isEmpty else {
            return .init(outputs: [], nextBefore: nil, filter: filter)
        }
        let outputs = try await Self.outputs(
            Self.eligibleOutputs(studyID: studyID, versions: versions, on: sql, matching: "\(selected) AND n.event_id IN (\(binds: eventIDs))"),
            on: sql
        )
        guard outputs.count == outputCount else { throw ServerError.conflict("Study data changed; restart from the first page") }
        return .init(outputs: outputs, nextBefore: groups.count > eventIDs.count ? outputs.last?.nodeID : nil, filter: filter)
    }

    /// The outputs of capture events in capture order, as eligible in the transaction's current view.
    func captureOutputs(events: [UUID], studyID: UUID, versions: Versions, scope: ExportScope) async throws -> [Output] {
        guard database.inTransaction, let sql = database as? any SQLDatabase else { throw AuditError.transactionRequired }
        let selection = try scope.outputPredicate(on: sql)
        return try await Self.outputs(
            Self.eligibleOutputs(studyID: studyID, versions: versions, on: sql, matching: "(\(selection)) AND n.event_id IN (\(binds: events))"),
            on: sql
        )
    }
}


extension StudyDataQuery {
    static func outputs(_ eligible: SQLQueryString, on sql: any SQLDatabase) async throws -> [Output] {
        try await sql.raw("""
            WITH eligible AS (\(eligible)) SELECT * FROM eligible ORDER BY received_at DESC, event_id DESC, node_id DESC
            """)
            .all()
            .map(Output.init(row:))
    }

    /// The stored `(received_at, event_id)` page position of the event that contains a node.
    static func position(ofEventWithNode node: UUID) -> SQLQueryString {
        """
        (SELECT event.received_at FROM clinical_event_nodes n JOIN clinical_events event ON event.id = n.event_id WHERE n.id = \(bind: node)),
        (SELECT n.event_id FROM clinical_event_nodes n WHERE n.id = \(bind: node))
        """
    }

    /// One row per output even when several exact consent revisions grant it. The winning
    /// record version is selected across custody before study filtering: never substitute an
    /// older authorized version when the actual current version has no grant for this study.
    static func eligibleOutputs(
        studyID: UUID, versions: Versions, on sql: any SQLDatabase, matching predicate: SQLQueryString = "TRUE"
    ) -> SQLQueryString {
        let current = ClinicalRecordStore.currentPredicate(on: sql)
        let selection: SQLQueryString = versions == .current ? current : "1 = 1"
        return """
            SELECT DISTINCT n.id AS node_id, n.event_id, n.source_id, e.id AS enrollment_id, e.participant_id,
                f.record_id, f.output_binding_id, n.full_url, event.received_at,
                CASE WHEN \(current) THEN 1 ELSE 0 END AS is_current
            FROM study_data_grants g
            JOIN enrollments e ON e.id = g.enrollment_id AND e.study_id = g.study_id
            JOIN enrollment_consents c ON c.id = g.consent_id AND c.enrollment_id = e.id AND c.revision = g.revision
            JOIN published_studies p ON p.id = g.publication_id AND p.study_id = g.study_id AND p.revision = g.revision
            JOIN clinical_event_nodes n ON n.id = g.node_id
            JOIN clinical_point_facts f ON f.node_id = n.id
            JOIN clinical_record_events r ON r.event_id = n.event_id
            JOIN clinical_events event ON event.id = n.event_id
            JOIN source_bindings s ON s.id = n.source_id AND s.participant_id = e.participant_id
            WHERE g.study_id = \(bind: studyID) AND e.withdrawn_at IS NULL
                AND NOT \(ClinicalRecordStore.retracted("f.record_id"))
                AND \(selection) AND \(ClinicalGraphStore.disclosurePredicate) AND (\(predicate))
            """
    }
}


extension StudyDataQuery {
    /// Selects a capture's candidate events once, in capture order, from one snapshot of the eligible outputs.
    /// PostgreSQL computes the selection once behind a transaction-local cursor; the runtime role has no TEMPORARY
    /// privilege. SQLite holds the writer lock for the whole capture, so its keyset batches read the same state.
    /// The capture holds its owners' participant and enrollment locks until it commits, so event acceptance, retraction,
    /// withdrawal and consent changes for them wait. Every page still reads its events' outputs again in the transaction's
    /// current view (`captureOutputs`), so an output that is no longer eligible when its page is read is left out.
    /// An event that becomes eligible only after the selection, such as by a retraction reversal, is not added.
    struct CaptureEvents {
        private static let cursor = "capture_events"
        private static let batch = 64

        private let sql: any SQLDatabase
        private let candidates: SQLQueryString
        private var pending: [(id: UUID, outputCount: Int)] = []
        private var last: UUID?
        private var exhausted = false

        init(studyID: UUID, versions: Versions, scope: ExportScope, on sql: any SQLDatabase) async throws {
            self.sql = sql
            let eligible = try StudyDataQuery.eligibleOutputs(studyID: studyID, versions: versions, on: sql, matching: scope.outputPredicate(on: sql))
            candidates = """
                WITH eligible AS (\(eligible)) SELECT event_id, received_at, COUNT(*) AS output_count FROM eligible
                """
            switch sql.dialect.name {
            case "postgresql":
                try await sql.raw("""
                    DECLARE \(ident: Self.cursor) NO SCROLL CURSOR FOR \(candidates)
                    GROUP BY event_id, received_at ORDER BY received_at DESC, event_id DESC
                    """)
                    .run()
            case "sqlite":
                break
            default:
                throw AuditError.unsupportedDatabase
            }
        }

        /// The next at most 16 complete events with at most 1,024 selected outputs, or none after the last event.
        mutating func next() async throws -> [UUID] {
            while pending.count < 16, !exhausted {
                let rows = try await fetch()
                exhausted = rows.count < Self.batch
                for row in rows {
                    let count = try row.decode(column: "output_count", as: Int.self)
                    guard (1...512).contains(count) else { throw StudyProjectionJSON.Failure.outputTooLarge }
                    pending.append((try row.decode(column: "event_id", as: UUID.self), count))
                }
                last = pending.last?.id
            }
            var events: [UUID] = [], outputCount = 0
            for event in pending.prefix(16) {
                guard events.isEmpty || outputCount + event.outputCount <= StudyDataQuery.maximumPageOutputs else { break }
                outputCount += event.outputCount
                events.append(event.id)
            }
            pending.removeFirst(events.count)
            return events
        }

        /// Closes the PostgreSQL cursor before the capture continues; it would also close when the transaction ends.
        func close() async throws {
            if sql.dialect.name == "postgresql" {
                try await sql.raw("CLOSE \(ident: Self.cursor)").run()
            }
        }

        private func fetch() async throws -> [any SQLRow] {
            if sql.dialect.name == "postgresql" {
                return try await sql.raw("FETCH FORWARD \(literal: Self.batch) FROM \(ident: Self.cursor)").all()
            }
            let boundary: SQLQueryString = last.map {
                "WHERE (received_at, event_id) < ((SELECT received_at FROM clinical_events WHERE id = \(bind: $0)), \(bind: $0))"
            } ?? ""
            return try await sql.raw("""
                \(candidates) \(boundary)
                GROUP BY event_id, received_at ORDER BY received_at DESC, event_id DESC LIMIT \(literal: Self.batch)
                """)
                .all()
        }
    }
}
