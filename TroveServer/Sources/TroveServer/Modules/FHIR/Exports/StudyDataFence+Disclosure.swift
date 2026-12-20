// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit


extension StudyDataQuery {
    private enum OwnerKey: String, CaseIterable {
        case participant = "participant_id"
        case enrollment = "enrollment_id"
    }

    private static var disclosureOwnerPageSize: Int { 128 }

    private static func lockOwnerPages(
        // swiftlint:disable:next discouraged_optional_collection
        _ key: OwnerKey, header: ExportMembership.Header, subjects: [UUID: UUID]?, lock: SQLQueryString, on sql: any SQLDatabase
    ) async throws {
        let explicitIDs = subjects.map { key == .participant ? Set($0.values) : Set($0.keys) } ?? []
        var remaining = explicitIDs.sorted()[...]
        var after: UUID?
        while true {
            try Task.checkCancellation()
            let captured = try await capturedOwnerKeys(key, job: header.id, after: after, on: sql)
            let page = Array(Set(captured)
                .union(remaining.prefix(disclosureOwnerPageSize))
                .sorted()
                .prefix(disclosureOwnerPageSize))
            guard let last = page.last else { break }

            switch key {
            case .participant:
                let rows = try await sql.raw("""
                    SELECT id FROM participants WHERE id IN (\(binds: page)) ORDER BY id \(lock)
                    """)
                    .all()
                guard rows.count == page.count else { throw ServerError.forbidden }
            case .enrollment:
                try await lockFrozenEnrollments(page, header: header, subjects: subjects, lock: lock, on: sql)
            }
            after = last
            remaining = remaining.drop { $0 <= last }
        }
    }

    /// Seek directly to the next distinct key in the membership index, even when one owner has many rows.
    private static func capturedOwnerKeys(
        _ key: OwnerKey, job: UUID, after: UUID?, on sql: any SQLDatabase
    ) async throws -> [UUID] {
        let column = key.rawValue
        let members: SQLQueryString = "FROM study_export_capture_members WHERE job_id = \(bind: job)"
        let boundary: SQLQueryString = after.map { "AND \(ident: column) > \(bind: $0)" } ?? ""
        let rows = try await sql.raw("""
            WITH RECURSIVE owner_keys(id, depth) AS (
                SELECT (SELECT \(ident: column) \(members) \(boundary) ORDER BY \(ident: column) LIMIT 1), 1
                UNION ALL
                SELECT (SELECT \(ident: column) \(members) AND \(ident: column) > owner_keys.id ORDER BY \(ident: column) LIMIT 1), depth + 1
                FROM owner_keys WHERE id IS NOT NULL AND depth < \(bind: Self.disclosureOwnerPageSize)
            )
            SELECT id FROM owner_keys WHERE id IS NOT NULL ORDER BY depth
            """)
            .all()
        var previous = after
        return try rows.map { row in
            let id = try row.decode(column: "id", as: UUID.self)
            guard previous.map({ $0 < id }) ?? true else { throw ServerError.unexpectedError }
            previous = id
            return id
        }
    }

    private static func lockFrozenEnrollments(
        // swiftlint:disable:next discouraged_optional_collection
        _ page: [UUID], header: ExportMembership.Header, subjects: [UUID: UUID]?, lock: SQLQueryString, on sql: any SQLDatabase
    ) async throws {
        let members: SQLQueryString = """
            FROM study_export_capture_members WHERE job_id = \(bind: header.id) AND enrollment_id = e.id
            """
        let rows = try await sql.raw("""
            SELECT e.id, e.participant_id, e.study_id, e.withdrawn_at,
                (SELECT participant_id \(members) ORDER BY participant_id LIMIT 1) AS first_owner,
                (SELECT participant_id \(members) ORDER BY participant_id DESC LIMIT 1) AS last_owner
            FROM enrollments e WHERE e.id IN (\(binds: page)) ORDER BY e.id \(lock)
            """)
            .all()
        guard rows.count == page.count else { throw ServerError.forbidden }
        try await RecoveryWithdrawal.requireAvailable(page, on: sql)
        for row in rows {
            let enrollment = try row.decode(column: "id", as: UUID.self)
            let participant = try row.decode(column: "participant_id", as: UUID.self)
            let first = try row.decode(column: "first_owner", as: UUID?.self)
            let last = try row.decode(column: "last_owner", as: UUID?.self)
            let selectedOwner = subjects?[enrollment]
            guard first == last else { throw ServerError.unexpectedError }
            guard try row.decode(column: "study_id", as: UUID.self) == header.studyID,
                  try row.decode(column: "withdrawn_at", as: Date?.self) == nil,
                  first.map({ $0 == participant }) ?? (selectedOwner != nil),
                  subjects == nil || selectedOwner == participant else { throw ServerError.forbidden }
        }
    }

    /// Lock all participants before locking any enrollment, then keep the locks through audit.
    /// Capture membership is sealed. Explicit subjects also need locks when they have no members.
    func lockFrozenOwners(_ header: ExportMembership.Header, scope: ExportScope) async throws {
        guard database.inTransaction else { throw AuditError.transactionRequired }
        guard let sql = database as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
        try await RecoveryStudyGrantRestriction.requireAvailable(header.studyID, on: database)
        let lock: SQLQueryString
        switch sql.dialect.name {
        case "postgresql":
            lock = "FOR SHARE"
        case "sqlite":
            // Take the writer lock even when there is no audit in this transaction, as in a segment guard.
            try await sql.raw("UPDATE participants SET id = id WHERE FALSE").run()
            lock = ""
        default:
            throw AuditError.unsupportedDatabase
        }

        let subjects: [UUID: UUID]? // swiftlint:disable:this discouraged_optional_collection
        do {
            subjects = try scope.verifiedSubjectOwners(header.subjectOwners)
        } catch {
            throw ServerError.forbidden
        }

        for key in OwnerKey.allCases {
            try await Self.lockOwnerPages(key, header: header, subjects: subjects, lock: lock, on: sql)
        }
    }
}
