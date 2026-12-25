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
import TroveAPIServer


/// Selects the omissions of a study's enrollments that are not withdrawn. An omission of several consents counts once.
struct StudyOmissionQuery: Sendable {
    static let maximumCounts = 4096
    private static let invalidCursor = ServerError.badRequest("Restart from the first omission page")

    let database: any Database

    private static func continuation(
        _ before: String?, studyID: UUID, visible: SQLQueryString, on sql: any SQLDatabase
    ) async throws -> SQLQueryString {
        guard let before else {
            return ""
        }
        let anchorID = try Self.anchorID(before, studyID: studyID)
        let anchor = try await sql.raw("SELECT o.id FROM collection_omissions o WHERE o.id = \(bind: anchorID) AND \(visible)").first()
        guard anchor != nil else { throw Self.invalidCursor }
        // Compare at database precision so a timestamp round trip cannot shift the page boundary.
        return """
            AND EXISTS (SELECT 1 FROM collection_omissions anchor WHERE anchor.id = \(bind: anchorID)
                AND (o.received_at < anchor.received_at OR (o.received_at = anchor.received_at AND o.id < anchor.id)))
            """
    }

    private static func counts(visible: SQLQueryString, on sql: any SQLDatabase) async throws -> [Components.Schemas.StudyOmissionCount] {
        let countRows = try await sql.raw("""
            SELECT o.profile, o.source_type_identifier, o.kind, r.code, COUNT(DISTINCT o.id) AS count
            FROM collection_omissions o JOIN collection_omission_reasons r ON r.omission_id = o.id
            WHERE \(visible)
            GROUP BY o.profile, o.source_type_identifier, o.kind, r.code
            ORDER BY o.profile, o.source_type_identifier, o.kind, r.code
            LIMIT \(bind: Self.maximumCounts + 1)
            """)
            .all()
        guard countRows.count <= Self.maximumCounts else {
            throw ServerError(
                status: .serviceUnavailable,
                title: "Omission Summary Too Large",
                detail: "The study has too many distinct omission reasons"
            )
        }
        return try countRows.map { row in
            .init(
                profile: try row.decode(column: "profile", as: String.self),
                sourceTypeIdentifier: try row.decode(column: "source_type_identifier", as: String.self),
                kind: try Self.kind(row.decode(column: "kind", as: String.self)),
                code: try row.decode(column: "code", as: String.self),
                count: try row.decode(column: "count", as: Int.self)
            )
        }
    }

    private static func omission(_ row: any SQLRow, on sql: any SQLDatabase) async throws -> Components.Schemas.StudyOmission {
        let id = try row.decode(column: "id", as: UUID.self)
        let reasons = try await sql.raw("""
            SELECT code, location FROM collection_omission_reasons WHERE omission_id = \(bind: id) ORDER BY ordinal
            """)
            .all()
            .map { row in
                Components.Schemas.CollectionOmissionReason(
                    code: try row.decode(column: "code", as: String.self), location: try row.decode(column: "location", as: String.self)
                )
            }
        // Every eligible target has the same enrollment for this study and participant.
        let subject = try row.decode(column: "enrollment_id", as: UUID.self)
        return .init(
            omissionId: id.uuidString.lowercased(),
            subject: subject.uuidString.lowercased(),
            origin: try row.decode(column: "source_kind", as: String.self) == SourceKind.serverWorker.rawValue
                ? .providerConnection : .participantApp,
            record: .init(
                kind: try Self.kind(row.decode(column: "kind", as: String.self)),
                profile: try row.decode(column: "profile", as: String.self),
                sourceTypeIdentifier: try row.decode(column: "source_type_identifier", as: String.self),
                sourceRecord: .init(
                    system: try row.decode(column: "record_system", as: String.self),
                    value: try row.decode(column: "record_value", as: String.self)
                ),
                effectiveStart: try row.decode(column: "effective_start", as: Date.self),
                effectiveEnd: try row.decode(column: "effective_end", as: Date?.self),
                reasons: reasons
            ),
            receivedAt: try row.decode(column: "received_at", as: Date.self)
        )
    }

    private static func cursor(studyID: UUID, omissionID: UUID) -> String {
        // This fixed-length payload encodes to 100 characters without Base64 padding.
        Data("1:\(studyID.uuidString):\(omissionID.uuidString)".utf8)
            .base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
    }

    private static func anchorID(_ cursor: String, studyID: UUID) throws -> UUID {
        let base64 = cursor.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        guard cursor.utf8.count == 100, let bytes = Data(base64Encoded: base64),
              bytes.base64EncodedString() == base64 else {
            throw invalidCursor
        }
        let parts = String(decoding: bytes, as: UTF8.self).split(separator: ":")
        guard parts.count == 3, parts[0] == "1", UUID(uuidString: String(parts[1])) == studyID,
              let anchor = UUID(uuidString: String(parts[2])) else {
            throw invalidCursor
        }
        return anchor
    }

    private static func kind(_ value: String) throws -> Components.Schemas.CollectionOmissionKind {
        guard let kind = Components.Schemas.CollectionOmissionKind(rawValue: value) else { throw ServerError.unexpectedError }
        return kind
    }

    func page(studyID: UUID, before: String?, limit: Int) async throws -> Components.Schemas.StudyOmissionPage {
        guard let sql = database as? any SQLDatabase, (1...100).contains(limit) else { throw ServerError.unexpectedError }
        let eligibleSubject = SQLQueryString("""
            SELECT e.id FROM collection_omission_targets t JOIN enrollments e ON e.id = t.enrollment_id
            WHERE t.omission_id = o.id AND t.study_id = \(bind: studyID) AND t.participant_id = o.participant_id
                AND e.study_id = t.study_id AND e.participant_id = t.participant_id AND e.withdrawn_at IS NULL
            """)
        let visible: SQLQueryString = "EXISTS (\(eligibleSubject))"
        let continuation = try await Self.continuation(before, studyID: studyID, visible: visible, on: sql)
        let summary = try await sql.raw("SELECT COUNT(*) AS count FROM collection_omissions o WHERE \(visible)").first()
        let total = try summary?.decode(column: "count", as: Int.self) ?? 0
        let counts = try await Self.counts(visible: visible, on: sql)
        let rows = try await sql.raw("""
            SELECT o.id, o.source_id, o.kind, o.profile, o.source_type_identifier, o.record_system, o.record_value,
                o.effective_start, o.effective_end, o.received_at, b.kind AS source_kind,
                (\(eligibleSubject) LIMIT 1) AS enrollment_id
            FROM collection_omissions o JOIN source_bindings b ON b.id = o.source_id
            WHERE \(visible) \(continuation)
            ORDER BY o.received_at DESC, o.id DESC
            LIMIT \(bind: limit + 1)
            """)
            .all()
        var omissions: [Components.Schemas.StudyOmission] = []
        for row in rows.prefix(limit) {
            omissions.append(try await Self.omission(row, on: sql))
        }
        let nextBefore = try rows.count > limit
            ? Self.cursor(studyID: studyID, omissionID: rows[limit - 1].decode(column: "id", as: UUID.self))
            : nil
        return .init(
            id: UUID().uuidString.lowercased(),
            studyId: studyID.uuidString.lowercased(),
            total: total,
            counts: counts,
            omissions: omissions,
            nextBefore: nextBefore
        )
    }
}


extension StudyService {
    /// Counts and one page of a study's omissions under the study data access rule, after committed disclosure intent.
    func omissionPage(studyID: UUID, before: String?, limit: Int) async throws -> Components.Schemas.StudyOmissionPage {
        let actor = try AuthContext.checkIsResearcher()
        _ = try await authorizationService.checkResearcherHasStudyDataAccess(studyID, actor: actor, on: repository.database)
        guard !repository.database.inTransaction else { throw AuditError.disclosureInsideTransaction }
        return try await repository.database.transaction { transaction in
            if let sql = transaction as? any SQLDatabase, sql.dialect.name == "postgresql" {
                try await sql.raw("SET TRANSACTION ISOLATION LEVEL READ COMMITTED").run()
            }
            let scope = try ExportScope(nil)
            let data = StudyDataQuery(database: transaction)
            // Counts cover every eligible enrollment, including owners outside the detail page.
            let owners = try await data.lockCaptureOwners(studyID: studyID, scope: scope)
            let study = try await self.repository.lockStudy(id: studyID, on: transaction)
            try await self.authorizationService.checkResearcherHasStudyDataAccess(study, actor: actor, on: transaction)
            try await data.verifyCaptureOwners(owners, studyID: studyID, scope: scope)
            let page = try await StudyOmissionQuery(database: transaction).page(studyID: studyID, before: before, limit: limit)
            try Task.checkCancellation()
            try await AuditRepository.recordDisclosureIntent(.init(
                context: actor.auditContext,
                action: .studyOmissionsDisclosure,
                scope: .study(studyID: studyID, groupID: study.$group.id),
                target: .init(id: page.id.requireId())
            ), on: transaction)
            return page
        }
    }
}
