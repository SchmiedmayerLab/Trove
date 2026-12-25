// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import FluentSQL
import Foundation
import SQLKit
import TroveAPITypes


extension TaskExportMember {
    /// Records read once per enrollment and publication while members are authorized in one call.
    struct AuthorizationCache {
        fileprivate var enrollments: [UUID: Enrollment] = [:]
        fileprivate var publications: [UUID: PublishedStudy] = [:]
        fileprivate var histories: [UUID: [ConsentCollectionTimeline.Window]] = [:]
    }

    struct ExportPage: Sendable {
        let members: [TaskExportMember]
        let next: String?
    }

    struct PrefetchCursor: Sendable {
        let artifactID: UUID
        let occurrence: String
    }

    struct PrefetchPage: Sendable {
        let members: [TaskExportMember]
        let next: PrefetchCursor?
    }

    enum ExportOrder {
        case occurrence(after: String? = nil)
        case prefetch(after: PrefetchCursor?)
    }

    private struct OutcomeAdmission {
        let consent: UUID
        let startedAt: Date
        let language: String
        let approval: UUID
    }

    static let maximumMembers = 1000
    private static let exportPageSize = 64

    private var outcomeAdmission: OutcomeAdmission? {
        if let completion {
            return .init(consent: completion.consent, startedAt: completion.startedAt, language: completion.language, approval: completion.approvalID)
        }
        return failure.map { .init(consent: $0.consent, startedAt: $0.startedAt, language: $0.language.rawValue, approval: $0.approvalID) }
    }

    /// Reads occurrences of the study's eligible enrollments, optionally restricted to those open by capture.
    /// A caller that relies on the members' state holds the participant and enrollment locks of every returned member.
    static func select(
        study: UUID,
        ids: [String]?, // swiftlint:disable:this discouraged_optional_collection
        on database: any Database,
        openedBy: Date? = nil,
        scope: ExportScope? = nil,
        pauses: PauseHistory? = nil,
        sealedCancellations: [String: Self] = [:]
    ) async throws -> [Self] {
        guard database.inTransaction, let sql = database as? any SQLDatabase else { throw AuditError.transactionRequired }
        if ids?.isEmpty == true || scope?.value.tasksAndQuestionnaires == false {
            return []
        }
        let subset: SQLQueryString = ids.map { "AND t.id IN (\(binds: $0))" } ?? ""
        let subjects = scope?.subjectPredicate(column: "e.id") ?? "TRUE"
        let opened = try openingSelection(openedBy, scope: scope, on: sql)
        let rows = try await rows(
            study: study, subset: "\(subset) AND \(subjects)", opened: opened, limit: maximumMembers + 1, on: sql
        )
        guard rows.count <= maximumMembers else { throw ServerError.conflict("Export exceeds the bounded snapshot capacity") }
        let history: PauseHistory
        if let pauses {
            history = pauses
        } else {
            history = try await .load(study: study, capturedAt: openedBy ?? .distantFuture, on: database)
        }
        let members = try await decode(rows, study: study, on: database, pauses: history, sealedCancellations: sealedCancellations)
        if let ids, Set(members.map(\.occurrence)) != Set(ids) { throw ServerError.forbidden }
        return members
    }

    /// Stable under the capture owner locks.
    static func exportPage(
        study: UUID, scope: ExportScope, after: String?, pauses: PauseHistory, on database: any Database
    ) async throws -> ExportPage {
        let rows = try await exportRows(study: study, openedBy: pauses.capturedAt, scope: scope, order: .occurrence(after: after), on: database)
        let members = try await decode(rows, study: study, on: database, pauses: pauses)
        return .init(members: members, next: members.count == exportPageSize ? members.last?.occurrence : nil)
    }

    /// Groups occurrences by archive before capture takes locks.
    static func publicationPrefetchPage(
        study: UUID, scope: ExportScope, after: PrefetchCursor?, pauses: PauseHistory, on database: any Database
    ) async throws -> PrefetchPage {
        try Task.checkCancellation()
        let rows = try await exportRows(study: study, openedBy: pauses.capturedAt, scope: scope, order: .prefetch(after: after), on: database)
        try Task.checkCancellation()
        let members = try await decode(rows, study: study, on: database, pauses: pauses)
        // Use the same artifact identity for SQL ordering, deduplication and the keyset cursor.
        for (row, member) in zip(rows, members) {
            guard try row.decode(column: "prefetch_artifact_id", as: UUID.self) == member.instrument.artifactID else {
                throw ServerError.forbidden
            }
        }
        let next = members.count == exportPageSize ? members.last.map {
            PrefetchCursor(artifactID: $0.instrument.artifactID, occurrence: $0.occurrence)
        } : nil
        return .init(members: members, next: next)
    }

    private static func exportRows(
        study: UUID, openedBy: Date, scope: ExportScope, order: ExportOrder, on database: any Database
    ) async throws -> [any SQLRow] {
        guard database.inTransaction, let sql = database as? any SQLDatabase else { throw AuditError.transactionRequired }
        let subjects = scope.subjectPredicate(column: "e.id")
        let opened = try openingSelection(openedBy, scope: scope, on: sql)
        return try await rows(study: study, subset: "AND \(subjects)", opened: opened, limit: exportPageSize, on: sql, order: order)
    }

    private static func decode(
        _ rows: [any SQLRow], study: UUID, on database: any Database, pauses: PauseHistory, sealedCancellations: [String: Self] = [:]
    ) async throws -> [Self] {
        var enrollments: [UUID: Enrollment] = [:]
        var members: [Self] = []
        for row in rows {
            try Task.checkCancellation()
            guard try row.decode(column: "opening_selected", as: Bool.self) else {
                throw ServerError.internalServerError("Stored task occurrence opening time is unavailable")
            }
            let id = try row.decode(column: "enrollment_id", as: UUID.self)
            if enrollments[id] == nil {
                guard let enrollment = try await Enrollment.find(id, on: database), enrollment.withdrawnAt == nil else {
                    throw ServerError.forbidden
                }
                enrollments[id] = enrollment
            }
            guard let enrollment = enrollments[id] else { throw ServerError.unexpectedError }
            let occurrence = try row.decode(column: "id", as: String.self)
            members.append(try Self(
                row: row, study: study, enrollment: enrollment, pauses: pauses, sealedCancellation: sealedCancellations[occurrence]
            ))
        }
        return members
    }

    /// Compares validated stored timestamps bytewise. NULL keeps invalid rows visible so capture fails closed.
    private static func openingSelection(_ cutoff: Date?, scope: ExportScope?, on sql: any SQLDatabase) throws -> SQLQueryString {
        let start = scope?.value.start
        let end = scope?.value.end
        guard cutoff != nil || start != nil || end != nil else {
            return "TRUE"
        }
        let value: SQLQueryString = sql.dialect.name == "sqlite"
            ? "json_extract(t.projection, '$.opensAt')"
            : "(CAST(t.projection AS jsonb) ->> 'opensAt')"
        let collation = sql.dialect.name == "sqlite" ? "BINARY" : "C"
        let opening: SQLQueryString = "\(value) COLLATE \(ident: collation)"
        let transcoder = TroveDateTranscoder()
        var predicate: SQLQueryString = "TRUE"
        if let cutoff {
            predicate = "\(predicate) AND \(opening) <= \(bind: try transcoder.encode(cutoff))"
        }
        if let start {
            predicate = "\(predicate) AND \(opening) >= \(bind: try transcoder.encode(start))"
        }
        if let end {
            predicate = "\(predicate) AND \(opening) < \(bind: try transcoder.encode(end))"
        }
        if sql.dialect.name == "sqlite" {
            return """
                CASE WHEN json_type(t.projection, '$.opensAt') = 'text'
                    AND length(CAST(\(value) AS BLOB)) = 27
                    AND \(value) GLOB (
                        '[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T[0-2][0-9]:[0-5][0-9]:[0-5][0-9].'
                        || '[0-9][0-9][0-9][0-9][0-9][0-9]Z'
                    )
                    AND substr(\(value), 1, 4) <> '0000'
                    AND substr(\(value), 12, 2) <= '23'
                    AND date(substr(\(value), 1, 10), '+0 days') = substr(\(value), 1, 10)
                    THEN \(predicate)
                END
                """
        }
        return #"""
            CASE WHEN jsonb_typeof(CAST(t.projection AS jsonb) -> 'opensAt') = 'string'
                AND \#(value) COLLATE "C" ~ (
                    '^[0-9]{4}-[0-9]{2}-[0-9]{2}T([01][0-9]|2[0-3]):' || '[0-5][0-9]:[0-5][0-9][.][0-9]{6}Z$'
                )
                AND pg_catalog.pg_input_is_valid(\#(value), 'timestamp with time zone')
                THEN \#(predicate)
            END
            """#
    }

    /// Rechecks each frozen assignment. Terminal members must still match their recorded evidence.
    /// A late outcome leaves an earlier assignment cancellation visible to this snapshot.
    static func check(
        _ tasks: [Self], study: Study, scope: ExportScope, pauses: PauseHistory, on database: any Database
    ) async throws {
        guard tasks.isEmpty || scope.value.tasksAndQuestionnaires else { throw ServerError.forbidden }
        let cancellations = Dictionary(uniqueKeysWithValues: tasks.lazy.filter { $0.status == .cancelled && !$0.excused }.map { ($0.occurrence, $0) })
        let current = try await select(
            study: study.requireID(),
            ids: tasks.map(\.occurrence),
            on: database,
            openedBy: pauses.capturedAt,
            scope: scope,
            pauses: pauses,
            sealedCancellations: cancellations
        )
        let byID = Dictionary(uniqueKeysWithValues: current.map { ($0.occurrence, $0) })
        var cache = AuthorizationCache()
        for member in tasks {
            guard let now = byID[member.occurrence], now.assignment == member.assignment, now.instrument == member.instrument,
                  now.assignedAt == member.assignedAt, now.window == member.window,
                  member.status == .ready || now == member else { throw ServerError.forbidden }
            try await member.authorize(group: study.$group.id, cache: &cache, on: database)
        }
    }

    /// A disclosure holds the owner locks of the export, which include this member's enrollment. Rendering holds none and
    /// only locks response artifacts, which are immutable once they are retained.
    func authorize(group: UUID, cache: inout AuthorizationCache, on database: any Database) async throws {
        guard database.inTransaction else { throw ServerError.forbidden }
        if cache.enrollments[enrollment] == nil { cache.enrollments[enrollment] = try await Enrollment.find(enrollment, on: database) }
        if cache.publications[instrument.publicationID] == nil {
            cache.publications[instrument.publicationID] = try await PublishedStudy.find(instrument.publicationID, on: database)
        }
        guard let enrollmentRow = cache.enrollments[enrollment],
              enrollmentRow.withdrawnAt == nil, enrollmentRow.$participant.id == participant,
              enrollmentRow.$study.id == instrument.studyID,
              let publication = cache.publications[instrument.publicationID],
              publication.$study.id == instrument.studyID, publication.revision == instrument.revision,
              publication.artifactID == instrument.artifactID else { throw ServerError.forbidden }
        guard let outcome = outcomeAdmission else {
            return
        }
        if cache.histories[enrollment] == nil {
            cache.histories[enrollment] = try await ConsentCollectionTimeline.load(enrollment: enrollmentRow, on: database, asOf: Date())
        }
        let history = cache.histories[enrollment] ?? []
        guard let interval = history.first(where: {
            $0.acceptance.consentID == outcome.consent && $0.acceptance.publicationID == instrument.publicationID &&
                $0.acceptance.revision == instrument.revision
        }) else { throw ServerError.forbidden }
        let consentWindow = TaskWindow(opensAt: interval.acceptance.acceptedAt, cutoffAt: interval.end)
        guard consentWindow.admits(outcome.startedAt) else { throw ServerError.forbidden }
        try await authorizeLanguage(outcome, publication: publication, on: database)
        if let completion { _ = try await responseReference(completion, group: group, on: database) }
    }

    private func authorizeLanguage(
        _ outcome: OutcomeAdmission, publication: PublishedStudy, on database: any Database
    ) async throws {
        guard let language = LanguageTag(rawValue: outcome.language), publication.taskPlan.schedules.contains(where: {
            $0.schedule.id == schedule && $0.schedule.componentId == instrument.componentID
                && $0.questionnaireSHA256 == instrument.sha256 && $0.language == instrument.baseLanguage
                && $0.administrationLanguages.contains(language.rawValue)
        }) else { throw ServerError.forbidden }
        do {
            let approval = try await TaskLanguageEvidence.approval(
                publication: publication, instrument: instrument, language: language, startedAt: outcome.startedAt, on: database
            )
            guard approval == outcome.approval else { throw ServerError.forbidden }
        } catch let error as ServerError where error.status == .conflict {
            throw ServerError.forbidden
        }
    }

    private func responseReference(_ completion: Completion, group: UUID, on database: any Database) async throws -> ArtifactReference {
        guard let sql = database as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
        // Capture and disclosure hold custody until commit. Private rendering reads outside the transaction.
        let lock: SQLQueryString = database.inTransaction && sql.dialect.name == "postgresql" ? "FOR SHARE" : ""
        let row = try await sql.raw("SELECT * FROM stored_artifacts WHERE id = \(bind: completion.responseArtifact) \(lock)")
            .first(decodingFluent: StoredArtifact.self)
        guard let row, row.state == .retained,
              row.ownerID == enrollment, row.purpose == .taskResponse, row.digest == completion.responseDigest,
              (1...FHIRValidationClient.maximumBytes).contains(row.byteCount),
              try row.reference().scope == .study(.init(studyID: instrument.studyID, groupID: group)) else { throw ServerError.forbidden }
        return try row.reference()
    }

    /// The accepted response bytes, read from retained storage and checked against the receipt digest.
    func acceptedResponse(group: UUID, using artifacts: ArtifactStore) async throws -> Data? {
        guard let completion else {
            return nil
        }
        let reference = try await responseReference(completion, group: group, on: artifacts.database)
        return try await artifacts.download(
            id: completion.responseArtifact,
            ownerID: enrollment,
            purpose: .taskResponse,
            expected: (reference.key, completion.responseDigest),
            scope: reference.scope
        )
    }
}
