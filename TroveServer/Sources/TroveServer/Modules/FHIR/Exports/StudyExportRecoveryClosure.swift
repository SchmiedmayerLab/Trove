// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit


/// Historical export custody verification on a fenced, isolated recovered database
/// and exact-version readback. This does not establish current disclosure authority.
enum StudyExportRecoveryClosure {
    enum Failure: Error, Equatable {
        case invalidLimits
        case snapshotRequired
        case unresolvedExportState
        case invalidReadyRecord
        case budgetExceeded
        case duplicateIdentity
        case evidenceUnavailable
        case snapshotExpired
        case invalidOwnership
    }

    struct Limits: Sendable {
        let maximumJobs: Int
        let maximumObjects: Int
        let maximumStoredBytes: UInt64
        let maximumLedgerRows: Int
        let maximumSnapshotMilliseconds: Int
    }

    /// Internal evidence for the closed recovery operator. The study is the owner
    /// of every object of this job and attempt. No captured scope or archive bytes
    /// are returned. The inventory must independently bind each object to a version.
    struct ExportEvidence: Sendable {
        let studyID: UUID
        let jobID: UUID
        let attemptID: UUID
        let scopeDigest: String
        let archiveByteCount: UInt64
        let archiveSHA256: String
        let segmentSize: Int
        let rootsSHA256: String
        let objects: [StudyExportArchiveStorage.ObjectEvidence]
    }

    private struct ReadyIdentity {
        let studyID: UUID
        let jobID: UUID
        let attemptID: UUID

        init(_ row: any SQLRow) throws {
            let job = try row.decode(column: "job_id", as: UUID.self)
            let attempt = try row.decode(column: "attempt_id", as: UUID.self)
            guard let study = try row.decode(column: "study_id", as: UUID?.self),
                  try row.decode(column: "owner_id", as: UUID?.self) == study,
                  try row.decode(column: "capture_job", as: UUID?.self) == job,
                  try row.decode(column: "execution_job", as: UUID?.self) == job,
                  try row.decode(column: "execution_attempt", as: UUID?.self) == attempt,
                  try row.decode(column: "index_attempt", as: UUID?.self) == attempt,
                  try row.decode(column: "retained_attempt", as: UUID?.self) == attempt,
                  try row.decode(column: "has_lease", as: Bool.self),
                  try row.decode(column: "retained", as: Bool.self) else {
                throw Failure.invalidReadyRecord
            }
            // Bound every encoded manifest/header/descriptor before loading its bytes.
            for column in ["membership_bytes", "manifest_bytes", "descriptor_bytes"] {
                guard let size = try row.decode(column: column, as: Int?.self),
                      (1...StudyExportRecoveryClosure.maximumRecordBytes).contains(size) else {
                    throw Failure.budgetExceeded
                }
            }
            studyID = study
            jobID = job
            attemptID = attempt
        }
    }

    private static let maximumRecordBytes = 1024 * 1024
    private static let ledgerTables = [
        "study_export_jobs", "study_export_capture_builds", "study_export_dispatch", "study_export_executions",
        "study_export_attempts", "study_export_index_builds", "study_export_files", "study_export_capture_members", "study_export_file_members"
    ]

    /// The caller owns the read-only transaction and must retain its recovered
    /// generation and selected version bindings through this entire verification.
    /// The storage provider must refuse missing or ambiguous version selection;
    /// this method never lists objects, selects current versions, or writes data.
    static func verify(
        on database: any Database, storage: ObjectStorageService, limits: Limits
    ) async throws -> [ExportEvidence] {
        do {
            return try await collect(on: database, storage: storage, limits: limits)
        } catch let failure as Failure {
            throw failure
        } catch let failure as StudyExportArchiveStorage.Failure {
            throw failure
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // SQL, decoding and readback diagnostics can contain private values.
            throw Failure.evidenceUnavailable
        }
    }

    private static func collect(
        on database: any Database, storage: ObjectStorageService, limits: Limits
    ) async throws -> [ExportEvidence] {
        guard (0..<Int.max).contains(limits.maximumJobs), limits.maximumObjects >= 0,
              (0...1_000_000).contains(limits.maximumLedgerRows),
              (1...120_000).contains(limits.maximumSnapshotMilliseconds) else { throw Failure.invalidLimits }
        let deadline = ContinuousClock().now.advanced(by: .milliseconds(Int64(limits.maximumSnapshotMilliseconds)))
        let sql = try await requireSnapshot(on: database, limits: limits)
        try await requireRelations(on: sql)
        try await requireLedgerBudget(on: sql, limit: limits.maximumLedgerRows, deadline: deadline)
        let rows = try await readyRows(on: sql, maximumJobs: limits.maximumJobs)
        try checkDeadline(deadline)
        try await requireResolvedRows(on: sql)
        try checkDeadline(deadline)
        var remainingObjects = limits.maximumObjects
        var remainingBytes = limits.maximumStoredBytes
        var jobs = Set<UUID>()
        var keys = Set<String>()
        var evidence: [ExportEvidence] = []
        for row in rows {
            try checkDeadline(deadline)
            let identity = try ReadyIdentity(row)
            guard jobs.insert(identity.jobID).inserted else { throw Failure.duplicateIdentity }
            let archive = try await readArchive(identity, on: sql)
            try checkDeadline(deadline)
            let descriptor = archive.descriptor
            let objects = try await verifyObjects(
                descriptor, from: storage, maximumObjects: remainingObjects, maximumStoredBytes: remainingBytes, deadline: deadline
            )
            guard objects.count <= remainingObjects else { throw Failure.budgetExceeded }
            remainingObjects -= objects.count
            for object in objects {
                guard keys.insert(object.key).inserted else { throw Failure.duplicateIdentity }
                guard object.byteCount > 0, UInt64(object.byteCount) <= remainingBytes else { throw Failure.budgetExceeded }
                remainingBytes -= UInt64(object.byteCount)
            }
            evidence.append(.init(
                studyID: identity.studyID,
                jobID: identity.jobID,
                attemptID: identity.attemptID,
                scopeDigest: archive.scopeDigest,
                archiveByteCount: descriptor.byteCount,
                archiveSHA256: descriptor.contentSHA256,
                segmentSize: descriptor.segmentSize,
                rootsSHA256: descriptor.rootsSHA256.map { String(format: "%02x", $0) }.joined(),
                objects: objects
            ))
        }
        try checkDeadline(deadline)
        return evidence
    }

    private static func checkDeadline(_ deadline: ContinuousClock.Instant) throws {
        try Task.checkCancellation()
        guard ContinuousClock().now < deadline else { throw Failure.snapshotExpired }
    }

    private static func verifyObjects(
        _ descriptor: StudyExportArchiveStorage.Descriptor,
        from storage: ObjectStorageService,
        maximumObjects: Int,
        maximumStoredBytes: UInt64,
        deadline: ContinuousClock.Instant
    ) async throws -> [StudyExportArchiveStorage.ObjectEvidence] {
        try await withThrowingTaskGroup(of: [StudyExportArchiveStorage.ObjectEvidence].self) { group in
            group.addTask {
                try await descriptor.recoveryEvidence(from: storage, maximumObjects: maximumObjects, maximumStoredBytes: maximumStoredBytes)
            }
            group.addTask {
                try await ContinuousClock().sleep(until: deadline)
                throw Failure.snapshotExpired
            }
            defer { group.cancelAll() }
            guard let evidence = try await group.next() else { throw Failure.evidenceUnavailable }
            try checkDeadline(deadline)
            return evidence
        }
    }

    private static func relationSchema(on sql: any SQLDatabase) -> String {
        sql.dialect.name == "sqlite" ? "main" : "public"
    }

    private static func requireSnapshot(on database: any Database, limits: Limits) async throws -> any SQLDatabase {
        guard database.inTransaction, let sql = database as? any SQLDatabase else { throw Failure.snapshotRequired }
        if sql.dialect.name == "postgresql" {
            // Check the namespace with qualified catalog functions before any
            // regular relation, operator, or timeout-setting lookup is used.
            guard let context = try await sql.raw("""
                SELECT pg_catalog.current_setting('transaction_read_only') AS read_only,
                       pg_catalog.current_setting('transaction_isolation') AS isolation,
                       pg_catalog.current_setting('row_security') AS row_security,
                       pg_catalog.current_schemas(false)::pg_catalog.text AS schemas,
                       pg_catalog.pg_my_temp_schema()::pg_catalog.int8 AS temp_schema
                """)
                .first(), try context.decode(column: "read_only", as: String.self) == "on",
                try ["repeatable read", "serializable"].contains(context.decode(column: "isolation", as: String.self)),
                try context.decode(column: "row_security", as: String.self) == "off",
                try context.decode(column: "schemas", as: String.self) == "{pg_catalog,public}",
                try context.decode(column: "temp_schema", as: Int64.self) == 0 else { throw Failure.snapshotRequired }
            guard let row = try await sql.raw("""
                SELECT (SELECT setting::bigint FROM pg_catalog.pg_settings WHERE name = 'statement_timeout' AND unit = 'ms') AS statement_ms,
                       (SELECT setting::bigint FROM pg_catalog.pg_settings WHERE name = 'lock_timeout' AND unit = 'ms') AS lock_ms,
                       (SELECT setting::bigint FROM pg_catalog.pg_settings WHERE name = 'transaction_timeout' AND unit = 'ms') AS transaction_ms
                """)
                .first(), let statement = try row.decode(column: "statement_ms", as: Int?.self),
                let lock = try row.decode(column: "lock_ms", as: Int?.self),
                let transaction = try row.decode(column: "transaction_ms", as: Int?.self),
                statement > 0, statement <= min(60_000, limits.maximumSnapshotMilliseconds),
                lock > 0, lock <= min(15_000, statement), transaction > 0, transaction <= limits.maximumSnapshotMilliseconds else {
                throw Failure.snapshotRequired
            }
        } else if sql.dialect.name == "sqlite" {
            let shadow = try await sql.raw("SELECT 1 FROM temp.sqlite_schema WHERE type IN ('table', 'view') LIMIT 1").first()
            guard shadow == nil, let row = try await sql.raw("PRAGMA query_only").first(),
                  try row.decode(column: "query_only", as: Int.self) == 1,
                  let busy = try await sql.raw("PRAGMA busy_timeout").first(),
                  (0...min(15_000, limits.maximumSnapshotMilliseconds)).contains(try busy.decode(column: "timeout", as: Int.self)) else {
                throw Failure.snapshotRequired
            }
        } else {
            throw Failure.snapshotRequired
        }
        return sql
    }

    private static func requireRelations(on sql: any SQLDatabase) async throws {
        let required = ledgerTables + ["studies", "enrollments", "participants"]
        let rows: [any SQLRow]
        if sql.dialect.name == "postgresql" {
            rows = try await sql.raw("""
                SELECT c.relname::text AS name FROM pg_catalog.pg_class c JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
                WHERE n.nspname = 'public' AND c.relname::text IN (\(binds: required))
                  AND c.relkind = 'r' AND c.relpersistence = 'p' AND NOT c.relrowsecurity AND NOT c.relforcerowsecurity
                  AND NOT EXISTS (SELECT 1 FROM pg_catalog.pg_inherits i WHERE i.inhrelid = c.oid OR i.inhparent = c.oid)
                """)
                .all()
        } else {
            rows = try await sql.raw("""
                SELECT name FROM pragma_table_list() WHERE schema = 'main' AND type = 'table' AND name IN (\(binds: required))
                """)
                .all()
        }
        guard rows.count == required.count, try Set(rows.map { try $0.decode(column: "name", as: String.self) }) == Set(required) else {
            throw Failure.snapshotRequired
        }
    }

    private static func requireLedgerBudget(on sql: any SQLDatabase, limit: Int, deadline: ContinuousClock.Instant) async throws {
        let schema = relationSchema(on: sql)
        var remaining = limit
        for table in ledgerTables {
            try checkDeadline(deadline)
            guard let row = try await sql.raw("""
                SELECT count(*) AS row_count FROM (SELECT 1 FROM \(ident: schema).\(ident: table) LIMIT \(bind: remaining + 1)) bounded
                """)
                .first() else { throw Failure.evidenceUnavailable }
            let count = try row.decode(column: "row_count", as: Int.self)
            guard count >= 0, count <= remaining else { throw Failure.budgetExceeded }
            remaining -= count
        }
        try checkDeadline(deadline)
    }
}


extension StudyExportRecoveryClosure {
    private static func requireResolvedRows(on sql: any SQLDatabase) async throws {
        let schema = relationSchema(on: sql)
        // A pending capture with no attempt is not a retained archive. An unresolved
        // attempt (even with an expired lease) can have uncertain writes and must
        // remain fenced. An abandoned attempt is unambiguous only after retirement.
        let invalid = try await sql.raw("""
            SELECT 1 FROM \(ident: schema).study_export_jobs j
            WHERE NOT EXISTS (SELECT 1 FROM \(ident: schema).study_export_capture_builds c WHERE c.job_id = j.id)
               OR NOT EXISTS (SELECT 1 FROM \(ident: schema).studies s WHERE s.id = j.study_id)
            UNION ALL
            SELECT 1 FROM \(ident: schema).study_export_capture_builds c
            WHERE NOT EXISTS (SELECT 1 FROM \(ident: schema).study_export_jobs j WHERE j.id = c.job_id)
            UNION ALL
            SELECT 1 FROM \(ident: schema).study_export_dispatch d
            WHERE NOT EXISTS (SELECT 1 FROM \(ident: schema).study_export_jobs j WHERE j.id = d.job_id)
            UNION ALL
            SELECT 1 FROM \(ident: schema).study_export_executions e
            WHERE NOT EXISTS (SELECT 1 FROM \(ident: schema).study_export_jobs j WHERE j.id = e.id)
               OR ((e.attempt_id IS NULL) <> (e.lease_expires_at IS NULL))
               OR (e.attempt_id IS NOT NULL AND NOT EXISTS (SELECT 1 FROM \(ident: schema).study_export_files f WHERE f.id = e.id))
            UNION ALL
            SELECT 1 FROM \(ident: schema).study_export_attempts a
            WHERE NOT EXISTS (SELECT 1 FROM \(ident: schema).study_export_executions e WHERE e.id = a.job_id)
               OR (NOT EXISTS (SELECT 1 FROM \(ident: schema).study_export_files f WHERE f.id = a.job_id AND f.attempt_id = a.attempt_id)
                   AND (a.cleanup_after IS NOT NULL OR a.last_deleted_at IS NULL))
            UNION ALL
            SELECT 1 FROM \(ident: schema).study_export_index_builds b
            WHERE NOT EXISTS (SELECT 1 FROM \(ident: schema).study_export_files f WHERE f.id = b.job_id AND f.attempt_id = b.attempt_id)
            UNION ALL
            SELECT 1 FROM \(ident: schema).study_export_capture_members m
            WHERE NOT EXISTS (SELECT 1 FROM \(ident: schema).study_export_capture_builds c WHERE c.job_id = m.job_id)
            UNION ALL
            SELECT 1 FROM \(ident: schema).study_export_file_members m
            WHERE NOT EXISTS (SELECT 1 FROM \(ident: schema).study_export_index_builds b WHERE b.job_id = m.job_id)
            LIMIT 1
            """)
            .first()
        guard invalid == nil else { throw Failure.unresolvedExportState }
    }

    private static func readyRows(on sql: any SQLDatabase, maximumJobs: Int) async throws -> [any SQLRow] {
        let schema = relationSchema(on: sql)
        // Start at the file table to catch ready files with missing parents; an
        // inner join would silently omit the very records recovery must account for.
        let rows = try await sql.raw("""
            SELECT f.id AS job_id, f.attempt_id, j.study_id, s.id AS owner_id, c.job_id AS capture_job,
                   e.id AS execution_job, e.attempt_id AS execution_attempt, b.attempt_id AS index_attempt,
                   a.attempt_id AS retained_attempt, e.lease_expires_at IS NOT NULL AS has_lease,
                   (a.cleanup_after IS NOT NULL AND a.last_deleted_at IS NULL) AS retained,
                   length(j.membership) AS membership_bytes, length(f.manifest) AS manifest_bytes,
                   length(f.content_descriptor) AS descriptor_bytes
            FROM \(ident: schema).study_export_files f
            LEFT JOIN \(ident: schema).study_export_jobs j ON j.id = f.id
            LEFT JOIN \(ident: schema).studies s ON s.id = j.study_id
            LEFT JOIN \(ident: schema).study_export_capture_builds c ON c.job_id = f.id
            LEFT JOIN \(ident: schema).study_export_executions e ON e.id = f.id
            LEFT JOIN \(ident: schema).study_export_index_builds b ON b.job_id = f.id
            LEFT JOIN \(ident: schema).study_export_attempts a ON a.job_id = f.id AND a.attempt_id = f.attempt_id
            ORDER BY f.id LIMIT \(bind: maximumJobs + 1)
            """)
            .all()
        guard rows.count <= maximumJobs else { throw Failure.budgetExceeded }
        return rows
    }

    private static func readArchive(
        _ identity: ReadyIdentity, on sql: any SQLDatabase
    ) async throws -> (descriptor: StudyExportArchiveStorage.Descriptor, scopeDigest: String) {
        let schema = relationSchema(on: sql)
        let receipt = try await StudyExportCaptureStore(sql: sql).receipt(studyID: identity.studyID, id: identity.jobID)
        let scope = try ExportScope(receipt.header.scope)
        guard try ExportScope.sameSelection(scope.value, receipt.header.scope),
              let row = try await sql.raw("""
                  SELECT f.manifest, f.record_count, f.content_descriptor, j.event_count, j.grant_page_count,
                         j.task_count, j.omission_evidence_rows
                  FROM \(ident: schema).study_export_files f JOIN \(ident: schema).study_export_jobs j ON j.id = f.id
                  WHERE f.id = \(bind: identity.jobID) AND f.attempt_id = \(bind: identity.attemptID)
                  """)
                  .first() else { throw Failure.invalidReadyRecord }
        let count = try row.decode(column: "record_count", as: Int.self)
        guard count >= 0, let members = try await sql.raw("""
            SELECT count(*) AS member_count, count(DISTINCT ordinal) AS distinct_count,
                   coalesce(min(ordinal), 0) AS first_ordinal, coalesce(max(ordinal), 0) AS last_ordinal
            FROM \(ident: schema).study_export_file_members WHERE job_id = \(bind: identity.jobID)
            """)
            .first(), try completeOrdinals(members, expected: count) else { throw Failure.invalidReadyRecord }
        try await requireCaptureCounts(identity.jobID, job: row, on: sql)
        try await requireCapturedOwners(receipt.header, scope: scope, on: sql)
        let ready = try StudyExportReadyRecord(
            snapshot: receipt.header,
            manifestData: row.decode(column: "manifest", as: Data.self),
            recordCount: count
        )
        guard ready.manifest.outputCount == receipt.outputCount, ready.manifest.versions == receipt.header.versions,
              ready.manifest.capturedAt == receipt.header.capturedAt else { throw Failure.invalidReadyRecord }
        let descriptor = try ready.archiveDescriptor(
            persisted: row.decode(column: "content_descriptor", as: Data.self), attemptID: identity.attemptID
        )
        return (descriptor, try ExportScope.auditVersion(receipt.header.scope))
    }

    private static func completeOrdinals(_ row: any SQLRow, expected: Int) throws -> Bool {
        try row.decode(column: "member_count", as: Int.self) == expected
            && row.decode(column: "distinct_count", as: Int.self) == expected
            && row.decode(column: "first_ordinal", as: Int.self) == (expected == 0 ? 0 : 1)
            && row.decode(column: "last_ordinal", as: Int.self) == expected
    }

    private static func requireCaptureCounts(_ jobID: UUID, job: any SQLRow, on sql: any SQLDatabase) async throws {
        let schema = relationSchema(on: sql)
        let columns = [
            "event": "event_count", "grant-page": "grant_page_count", "task": "task_count",
            "omission-evidence": "omission_evidence_rows"
        ]
        var expected = try columns.mapValues { try job.decode(column: $0, as: Int.self) }
        guard expected.values.allSatisfy({ $0 >= 0 }) else { throw Failure.invalidReadyRecord }
        let rows = try await sql.raw("""
            SELECT kind, count(*) AS member_count, count(DISTINCT ordinal) AS distinct_count,
                   min(ordinal) AS first_ordinal, max(ordinal) AS last_ordinal
            FROM \(ident: schema).study_export_capture_members WHERE job_id = \(bind: jobID) GROUP BY kind LIMIT 5
            """)
            .all()
        for row in rows {
            let kind = try row.decode(column: "kind", as: String.self)
            guard let count = expected.removeValue(forKey: kind), count > 0,
                  try completeOrdinals(row, expected: count) else { throw Failure.invalidReadyRecord }
        }
        guard expected.values.allSatisfy({ $0 == 0 }) else { throw Failure.invalidReadyRecord }
    }

    private static func requireCapturedOwners(_ header: ExportMembership.Header, scope: ExportScope, on sql: any SQLDatabase) async throws {
        let schema = relationSchema(on: sql)
        // The sealed selection uses the native capture-time representation, even
        // for explicit subjects with no member rows. Current withdrawal and grants
        // belong to the separate journal admission check.
        let subjects: [UUID: UUID]? // swiftlint:disable:this discouraged_optional_collection
        do {
            subjects = try scope.verifiedSubjectOwners(header.subjectOwners)
        } catch {
            throw Failure.invalidOwnership
        }
        if let subjects, !subjects.isEmpty {
            let selected = Array(subjects.keys).sorted()
            let rows = try await sql.raw("""
                SELECT e.id, e.participant_id FROM \(ident: schema).enrollments e
                JOIN \(ident: schema).participants p ON p.id = e.participant_id
                WHERE e.study_id = \(bind: header.studyID) AND e.id IN (\(binds: selected)) LIMIT \(bind: selected.count + 1)
                """)
                .all()
            guard rows.count == selected.count else { throw Failure.invalidOwnership }
            var seen = Set<UUID>()
            for row in rows {
                let enrollment = try row.decode(column: "id", as: UUID.self)
                guard seen.insert(enrollment).inserted,
                      try subjects[enrollment] == row.decode(column: "participant_id", as: UUID.self) else { throw Failure.invalidOwnership }
            }
        }
        let invalid = try await sql.raw("""
            SELECT 1 FROM \(ident: schema).study_export_capture_members m
            LEFT JOIN \(ident: schema).enrollments e ON e.id = m.enrollment_id
            LEFT JOIN \(ident: schema).participants p ON p.id = m.participant_id
            WHERE m.job_id = \(bind: header.id) AND (e.id IS NULL OR p.id IS NULL OR e.study_id IS NULL OR e.participant_id IS NULL
                  OR e.study_id <> \(bind: header.studyID) OR e.participant_id <> m.participant_id) LIMIT 1
            """)
            .first()
        guard invalid == nil else { throw Failure.invalidOwnership }
        if let subjects {
            let captured = try await sql.raw("""
                SELECT DISTINCT enrollment_id, participant_id FROM \(ident: schema).study_export_capture_members
                WHERE job_id = \(bind: header.id) LIMIT \(bind: subjects.count + 1)
                """)
                .all()
            guard captured.count <= subjects.count else { throw Failure.invalidOwnership }
            for row in captured {
                let enrollment = try row.decode(column: "enrollment_id", as: UUID.self)
                guard try subjects[enrollment] == row.decode(column: "participant_id", as: UUID.self) else { throw Failure.invalidOwnership }
            }
        }
    }
}
