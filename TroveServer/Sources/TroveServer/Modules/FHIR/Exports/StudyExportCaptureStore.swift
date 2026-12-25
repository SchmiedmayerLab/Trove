// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import SQLKit


struct StudyExportCaptureStore: Sendable {
    private enum Kind: String {
        case grantPage = "grant-page"
        case event, task
        case omissionEvidence = "omission-evidence"
    }

    struct Event: Codable {
        let outputs: [StudyDataQuery.Output]
        var grants: [ExportMembership.Grant]
        let enrollmentEnd: Date?
        let receivesDeviceUnits: Bool
        var additionalGrantCount: Int?
    }

    private struct TaskMember: Codable {
        let task: TaskExportMember
        let enrollmentEnd: Date?
    }

    struct Receipt: Sendable {
        let header: ExportMembership.Header
        fileprivate let grantPageCount: Int64
        fileprivate let eventCount: Int64
        let taskCount: Int64
        fileprivate let omissionEvidenceRows: Int64
        fileprivate let omissionWatermark: Int64
        let outputCount: Int

        var hasClinicalEvents: Bool { eventCount > 0 }
    }

    private struct Row {
        let owner: Owner
        let bytes: Data
        let revision: Int?
    }

    fileprivate struct Owner {
        let participant: UUID
        let enrollment: UUID
    }

    /// The cursor names only sealed grant pages. Later live grants cannot enter the stream.
    struct GrantPages {
        fileprivate let store: StudyExportCaptureStore
        fileprivate let job: UUID
        fileprivate let owner: Owner
        fileprivate let after: Int64
        let event: Event

        /// A sealed event with only inline grants needs no further page read.
        var isInline: Bool { event.additionalGrantCount == nil }

        nonisolated(nonsending) func read(_ visit: ([ExportMembership.Grant], Bool) async throws -> Void) async throws {
            var remaining = event.additionalGrantCount ?? 0
            var covered = Set(event.grants.map(\.nodeID))
            let nodes = Set(event.outputs.map(\.nodeID))
            try await visit(event.grants, remaining == 0)
            var previous = event.grants.last?.id
            var ordinal = after
            while remaining > 0 {
                try Task.checkCancellation()
                ordinal += 1
                guard let row = try await store.sql.raw("""
                    SELECT member, participant_id, enrollment_id FROM study_export_capture_members
                    WHERE job_id = \(bind: job) AND kind = 'grant-page' AND ordinal = \(bind: ordinal)
                    """)
                    .first(),
                    try row.decode(column: "participant_id", as: UUID.self) == owner.participant,
                    try row.decode(column: "enrollment_id", as: UUID.self) == owner.enrollment else { throw ServerError.unexpectedError }
                let page = try StudyExportCaptureStore.decode(
                    [ExportMembership.Grant].self, from: row.decode(column: "member", as: Data.self), using: JSONDecoder()
                )
                guard page.count == min(remaining, grantsPerPage) else { throw ServerError.unexpectedError }
                for grant in page {
                    guard previous.map({ $0 < grant.id }) == true, nodes.contains(grant.nodeID), grant.enrollmentID == owner.enrollment else {
                        throw ServerError.unexpectedError
                    }
                    previous = grant.id
                    covered.insert(grant.nodeID)
                }
                // Inline-only events are complete by validation. Check sealed pages before the final batch.
                guard remaining > page.count || covered == nodes else { throw ServerError.unexpectedError }
                try await visit(page, remaining == page.count)
                remaining -= page.count
            }
        }
    }

    struct Writer {
        fileprivate let store: StudyExportCaptureStore
        let header: ExportMembership.Header
        let omissionWatermark: Int64
        private var grantPageCount: Int64 = 0
        private var eventCount: Int64 = 0
        private var taskCount: Int64 = 0
        private var omissionEvidenceRows: Int64 = 0
        private(set) var outputCount = 0

        fileprivate init(store: StudyExportCaptureStore, header: ExportMembership.Header, omissionWatermark: Int64) {
            self.store = store
            self.header = header
            self.omissionWatermark = omissionWatermark
        }

        static func omissionEncoder() -> JSONEncoder {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            return encoder
        }

        nonisolated(nonsending) mutating func appendEvent(
            _ outputs: [StudyDataQuery.Output],
            enrollment: StudyDataFence.EnrollmentSnapshot,
            receiving: Bool,
            next: (UUID?) async throws -> [StudyDataFence.Grant]
        ) async throws {
            guard let first = outputs.first, first.enrollmentID == enrollment.id, outputs.allSatisfy({
                $0.enrollmentID == enrollment.id && $0.participantID == first.participantID && $0.eventID == first.eventID
            }), StudyExportCaptureStore.descending(outputs) else { throw ServerError.unexpectedError }
            let owner = Owner(participant: first.participantID, enrollment: enrollment.id)
            let encoder = JSONEncoder()
            var event = Event(outputs: outputs, grants: [], enrollmentEnd: enrollment.endsAt, receivesDeviceUnits: receiving)
            var remaining = Set(outputs.map(\.nodeID))
            let nodes = remaining
            var cursor: UUID?
            repeat {
                try Task.checkCancellation()
                let page = try await next(cursor)
                guard !page.isEmpty else { break }
                guard page.count <= StudyExportCaptureStore.grantsPerPage else { throw ServerError.unexpectedError }
                for grant in page {
                    guard cursor.map({ $0 < grant.id }) ?? true, grant.enrollmentID == enrollment.id, nodes.contains(grant.nodeID) else {
                        throw ServerError.unexpectedError
                    }
                    remaining.remove(grant.nodeID)
                    cursor = grant.id
                }
                let grants = page.map(ExportMembership.Grant.init)
                if event.grants.isEmpty {
                    event.grants = grants
                } else {
                    grantPageCount += 1
                    event.additionalGrantCount = (event.additionalGrantCount ?? 0) + grants.count
                    try await store.insert(encoder.encode(grants), job: header.id, kind: .grantPage, ordinal: grantPageCount, owner: owner)
                }
                if page.count < StudyExportCaptureStore.grantsPerPage { break }
            } while true
            guard remaining.isEmpty else { throw ServerError.conflict("Study data changed; restart from the first page") }
            eventCount += 1
            try await store.insert(encoder.encode(event), job: header.id, kind: .event, ordinal: eventCount, owner: owner)
            outputCount += outputs.count
        }

        mutating func append(
            _ tasks: [TaskExportMember], enrollments: [UUID: StudyDataFence.EnrollmentSnapshot]
        ) async throws {
            let encoder = JSONEncoder()
            for task in tasks {
                let owner = Owner(participant: task.participant, enrollment: task.enrollment)
                guard let enrollment = enrollments[task.enrollment] else { throw ServerError.unexpectedError }
                let member = TaskMember(task: task, enrollmentEnd: enrollment.endsAt)
                taskCount += 1
                try await store.insert(
                    encoder.encode(member), job: header.id, kind: .task, ordinal: taskCount, owner: owner, revision: task.instrument.revision
                )
                outputCount += task.completion == nil ? 1 : 2
            }
        }

        mutating func appendOmissionEvidence(_ evidence: [StudyExportOmissionEvidence]) async throws {
            let encoder = Self.omissionEncoder()
            for member in evidence {
                try member.requireRegisteredReason()
                let owner = Owner(participant: member.participantID, enrollment: member.enrollmentID)
                omissionEvidenceRows += 1
                try await store.insert(
                    encoder.encode(member), job: header.id, kind: .omissionEvidence, ordinal: omissionEvidenceRows, owner: owner
                )
            }
        }

        /// The root insert seals the exact counts. The caller's transaction also owns audit and dispatch.
        func seal(request: UUID) async throws {
            let bytes = try JSONEncoder().encode(header)
            guard let inserted = try await store.sql.raw("""
                INSERT INTO study_export_jobs (id, study_id, request_id, membership, event_count, grant_page_count, task_count,
                    omission_evidence_rows, omission_watermark, output_count)
                VALUES (\(bind: header.id), \(bind: header.studyID), \(bind: request), \(bind: bytes),
                    \(bind: eventCount), \(bind: grantPageCount), \(bind: taskCount), \(bind: omissionEvidenceRows), \(bind: omissionWatermark), \(bind: outputCount))
                ON CONFLICT (study_id, request_id) DO NOTHING RETURNING id
                """)
                .first(), try inserted.decode(column: "id", as: UUID.self) == header.id else {
                throw ServerError.conflict("Concurrent export creation; retry the same request")
            }
        }
    }

    static let grantsPerPage = 128

    let sql: any SQLDatabase
    /// Publication reads every captured page again before it writes, after the heartbeat has stopped. Reading then renews this lease.
    var lease: StudyExportExecution.Lease?

    private static func decode<Value: Decodable>(_ type: Value.Type, from bytes: Data, using decoder: JSONDecoder) throws -> Value {
        do {
            return try decoder.decode(type, from: bytes)
        } catch is DecodingError {
            throw ServerError.unexpectedError
        }
    }

    private static func descending(_ outputs: [StudyDataQuery.Output]) -> Bool {
        zip(outputs, outputs.dropFirst()).allSatisfy { $0.nodeID > $1.nodeID }
    }

    /// The first page is inline. Only a full first page can precede sealed grant pages.
    private static func validate(_ event: Event, owner: Owner) throws -> StudyDataQuery.Output {
        let nodes = Set(event.outputs.map(\.nodeID))
        let granted = Set(event.grants.map(\.nodeID))
        guard (1...512).contains(event.outputs.count), let first = event.outputs.first,
              event.outputs.allSatisfy({
                  $0.eventID == first.eventID && $0.receivedAt == first.receivedAt &&
                      $0.enrollmentID == owner.enrollment && $0.participantID == owner.participant
              }),
              descending(event.outputs),
              (1...grantsPerPage).contains(event.grants.count),
              zip(event.grants, event.grants.dropFirst()).allSatisfy({ $0.id < $1.id }),
              event.additionalGrantCount.map({ $0 > 0 && event.grants.count == grantsPerPage }) ?? (granted == nodes),
              granted.isSubset(of: nodes),
              event.grants.allSatisfy({ $0.enrollmentID == owner.enrollment }) else { throw ServerError.unexpectedError }
        return first
    }

    func omissionWatermark(studyID: UUID) async throws -> Int64 {
        let latest = CreateCollectionOmissions.latestAdmission(study: "\(bind: studyID)")
        guard let row = try await sql.raw("SELECT (\(latest)) AS watermark").first() else { throw ServerError.unexpectedError }
        return try row.decode(column: "watermark", as: Int64.self)
    }

    /// Call with the study and capture owners locked through sealing.
    func begin(_ header: ExportMembership.Header) async throws -> Writer {
        if sql.dialect.name != "sqlite" {
            let lock = CreateCollectionOmissions.admissionOrderLock(study: "\(bind: header.studyID)")
            try await sql.raw("SELECT \(lock)").run()
        }
        try await sql.raw("INSERT INTO study_export_capture_builds (job_id) VALUES (\(bind: header.id))").run()
        return try await Writer(store: self, header: header, omissionWatermark: omissionWatermark(studyID: header.studyID))
    }

    private func insert(_ bytes: Data, job: UUID, kind: Kind, ordinal: Int64, owner: Owner, revision: Int? = nil) async throws {
        try await sql.raw("""
            INSERT INTO study_export_capture_members (job_id, kind, ordinal, participant_id, enrollment_id, member, task_revision)
            VALUES (\(bind: job), \(bind: kind.rawValue), \(bind: ordinal), \(bind: owner.participant), \(bind: owner.enrollment),
                \(bind: bytes), \(bind: revision))
            """)
            .run()
    }
}


extension StudyExportCaptureStore {
    func receipt(studyID: UUID, id: UUID) async throws -> Receipt {
        guard let row = try await sql.raw("""
            SELECT membership, event_count, grant_page_count, task_count, omission_evidence_rows, omission_watermark, output_count
            FROM study_export_jobs
            WHERE study_id = \(bind: studyID) AND id = \(bind: id)
            """)
            .first() else { throw ServerError.notFound("Export not found") }
        let header = try Self.decode(
            ExportMembership.Header.self, from: row.decode(column: "membership", as: Data.self), using: JSONDecoder()
        )
        guard header.studyID == studyID, header.id == id else { throw ServerError.unexpectedError }
        return try .init(
            header: header,
            grantPageCount: row.decode(column: "grant_page_count", as: Int64.self),
            eventCount: row.decode(column: "event_count", as: Int64.self),
            taskCount: row.decode(column: "task_count", as: Int64.self),
            omissionEvidenceRows: row.decode(column: "omission_evidence_rows", as: Int64.self),
            omissionWatermark: row.decode(column: "omission_watermark", as: Int64.self),
            outputCount: row.decode(column: "output_count", as: Int.self)
        )
    }

    nonisolated(nonsending) func verifyOmissionEvidence(_ receipt: Receipt, scope: ExportScope) async throws {
        let encoder = Writer.omissionEncoder()
        var after: StudyExportOmissionEvidence?
        try await read(receipt, kind: .omissionEvidence) { rows in
            // Capture and replay share the indexed evidence order. Fetch the same batch size as the sealed page.
            let expected = try await StudyExportOmissionCounts.page(
                receipt.header, scope: scope, through: receipt.omissionWatermark, after: after, on: sql, limit: rows.count
            )
            guard expected.count == rows.count else { throw ServerError.unexpectedError }
            for (row, member) in zip(rows, expected) {
                guard row.owner.enrollment == member.enrollmentID, row.owner.participant == member.participantID,
                      try row.bytes == encoder.encode(member) else { throw ServerError.unexpectedError }
                try member.requireRegisteredReason()
            }
            after = expected.last
        }
        let extra = try await StudyExportOmissionCounts.page(
            receipt.header, scope: scope, through: receipt.omissionWatermark, after: after, on: sql, limit: 1
        )
        guard extra.isEmpty else { throw ServerError.unexpectedError }
    }

    /// A tombstone suppresses the source record across all versions. Reads only the sealed event rows and uses the same
    /// active-tombstone rule as live eligibility. A retraction that commits during the search can be missed.
    nonisolated(nonsending) func requireNoClinicalRetractions(_ receipt: Receipt) async throws {
        let decoder = JSONDecoder()
        try await read(receipt, kind: .event) { rows in
            var records: Set<UUID> = []
            for row in rows {
                let event = try Self.decode(Event.self, from: row.bytes, using: decoder)
                _ = try Self.validate(event, owner: row.owner)
                records.formUnion(event.outputs.map(\.recordID))
            }
            let ids = Array(records)
            for offset in stride(from: 0, to: ids.count, by: 128) {
                try Task.checkCancellation()
                let batch = Array(ids[offset..<min(offset + 128, ids.count)])
                let retracted = try await sql.raw("""
                    SELECT 1 FROM clinical_source_records r
                    WHERE r.id IN (\(binds: batch)) AND \(ClinicalRecordStore.retracted("r.id"))
                    LIMIT 1
                    """)
                    .first()
                guard retracted == nil else { throw ServerError.forbidden }
            }
        }
    }

    /// Visits each sealed group of up to 16 events in capture order. Each event's cursor names its own grant pages.
    nonisolated(nonsending) func forEachClinicalBatch(
        _ receipt: Receipt, replay: Replay, consume: ([GrantPages]) async throws -> Void
    ) async throws {
        var previous: UUID?
        var grantCursor: Int64 = 0
        try await read(receipt, kind: .event) { rows in
            let events = try rows.map { row in try Self.decode(Event.self, from: row.bytes, using: JSONDecoder()) }
            let first = try zip(rows, events).map { try Self.validate($0.1, owner: $0.0.owner) }
            try await checkEventOrder((previous.map { [$0] } ?? []) + first.map(\.eventID))
            previous = first.last?.eventID
            try await replay.validateEnds(zip(rows, events).map { ($0.0.owner.enrollment, $0.1.enrollmentEnd) })
            let batch = try zip(rows, events).map { row, event in
                let count = event.additionalGrantCount ?? 0
                let pageCount = count == 0 ? 0 : Int64((count - 1) / Self.grantsPerPage + 1)
                guard pageCount <= receipt.grantPageCount - grantCursor else { throw ServerError.unexpectedError }
                let pages = GrantPages(store: self, job: receipt.header.id, owner: row.owner, after: grantCursor, event: event)
                grantCursor += pageCount
                return pages
            }
            try await consume(batch)
        }
        guard grantCursor == receipt.grantPageCount else { throw ServerError.unexpectedError }
    }

    private func checkEventOrder(_ expected: [UUID]) async throws {
        // The database compares its original timestamp representation, including precision
        // that might disappear when decoding to Date. Include the preceding page's last key.
        let rows = try await sql.raw("""
            SELECT id FROM clinical_events WHERE id IN (\(binds: expected))
            ORDER BY received_at DESC, id DESC
            """)
            .all()
        guard try rows.map({ try $0.decode(column: "id", as: UUID.self) }) == expected else {
            throw ServerError.unexpectedError
        }
    }

    nonisolated(nonsending) func forEachTaskPage(
        _ receipt: Receipt, replay: Replay, revision: Int? = nil, consume: ([TaskExportMember]) async throws -> Void
    ) async throws {
        let decoder = JSONDecoder()
        var previous: String?
        try await read(receipt, kind: .task, revision: revision) { rows in
            var tasks: [TaskExportMember] = []
            var capturedEnds: [(enrollment: UUID, end: Date?)] = []
            for row in rows {
                let member = try Self.decode(TaskMember.self, from: row.bytes, using: decoder)
                guard row.revision == member.task.instrument.revision,
                      member.task.participant == row.owner.participant, member.task.enrollment == row.owner.enrollment,
                      previous.map({ $0 < member.task.occurrence }) ?? true else { throw ServerError.unexpectedError }
                capturedEnds.append((row.owner.enrollment, member.enrollmentEnd))
                previous = member.task.occurrence
                tasks.append(member.task)
            }
            try await replay.validateEnds(capturedEnds)
            try await consume(tasks)
        }
    }

    func taskInstruments(_ receipt: Receipt, revision: Int) async throws -> [PublishedStudyService.TaskInstrument] {
        var components: [UUID: PublishedStudyService.TaskInstrument] = [:]
        try await Replay.with { replay in
            try await forEachTaskPage(receipt, replay: replay, revision: revision) { page in
                for task in page {
                    let instrument = task.instrument
                    if let prior = components[instrument.componentID], prior != instrument { throw ServerError.unexpectedError }
                    components[instrument.componentID] = instrument
                }
            }
        }
        return Array(components.values)
    }

    func nextTaskRevision(_ receipt: Receipt, after revision: Int) async throws -> Int? {
        let row = try await sql.raw("""
            SELECT task_revision FROM study_export_capture_members
            WHERE job_id = \(bind: receipt.header.id) AND kind = 'task' AND task_revision > \(bind: revision)
            ORDER BY task_revision LIMIT 1
            """)
            .first()
        return try row?.decode(column: "task_revision", as: Int.self)
    }

    nonisolated(nonsending) private func read(
        _ receipt: Receipt, kind: Kind, revision: Int? = nil, consume: ([Row]) async throws -> Void
    ) async throws {
        let count = switch kind {
        case .grantPage: receipt.grantPageCount
        case .event: receipt.eventCount
        case .task: receipt.taskCount
        case .omissionEvidence: receipt.omissionEvidenceRows
        }
        let limit = kind == .event ? 16 : 64
        let filter: SQLQueryString = revision.map { "AND task_revision = \(bind: $0)" } ?? ""
        let clock = ContinuousClock()
        var renewAfter = clock.now
        var cursor: Int64 = 0
        while cursor < count {
            try Task.checkCancellation()
            if let lease, clock.now >= renewAfter {
                guard try await StudyExportExecution(sql: sql).renew(lease) else {
                    throw ServerError.conflict("Export execution lease expired or was replaced")
                }
                renewAfter = clock.now + .seconds(30)
            }
            let rows = try await sql.raw("""
                SELECT ordinal, participant_id, enrollment_id, member, task_revision FROM study_export_capture_members
                WHERE job_id = \(bind: receipt.header.id) AND kind = \(bind: kind.rawValue) AND ordinal > \(bind: cursor) \(filter)
                ORDER BY ordinal LIMIT \(bind: limit)
                """)
                .all()
            if rows.isEmpty, revision != nil {
                return
            }
            guard !rows.isEmpty else { throw ServerError.unexpectedError }
            let page = try rows.map { row in
                let ordinal = try row.decode(column: "ordinal", as: Int64.self)
                guard ordinal <= count, revision == nil ? ordinal == cursor + 1 : ordinal > cursor else { throw ServerError.unexpectedError }
                cursor = ordinal
                return try Row(
                    owner: .init(
                        participant: row.decode(column: "participant_id", as: UUID.self),
                        enrollment: row.decode(column: "enrollment_id", as: UUID.self)
                    ),
                    bytes: row.decode(column: "member", as: Data.self),
                    revision: row.decode(column: "task_revision", as: Int?.self)
                )
            }
            try await consume(page)
        }
    }
}
