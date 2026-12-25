// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import FluentSQL
import Foundation
import SQLKit
import TroveAPITypes


extension TaskExportMember {
    /// Everything that the authorization of a page of members reads, loaded with a fixed number of statements.
    private struct Evidence {
        var enrollments: [UUID: Enrollment] = [:]
        var publications: [UUID: PublishedStudy] = [:]
        var histories: [UUID: [ConsentCollectionTimeline.Window]] = [:]
        var approvals: [QuestionnaireLanguageApproval] = []
        var responses: [UUID: StoredArtifact] = [:]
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
        let enrollments = try await Self.enrollments(rows.map { try $0.decode(column: "enrollment_id", as: UUID.self) }, on: database)
        var members: [Self] = []
        for row in rows {
            try Task.checkCancellation()
            guard try row.decode(column: "opening_selected", as: Bool.self) else {
                throw ServerError.internalServerError("Stored task occurrence opening time is unavailable")
            }
            let id = try row.decode(column: "enrollment_id", as: UUID.self)
            guard let enrollment = enrollments[id], enrollment.withdrawnAt == nil else { throw ServerError.forbidden }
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
        for member in tasks {
            guard let now = byID[member.occurrence], now.assignment == member.assignment, now.instrument == member.instrument,
                  now.assignedAt == member.assignedAt, now.window == member.window,
                  member.status == .ready || now == member else { throw ServerError.forbidden }
        }
        try await authorize(tasks, group: study.$group.id, on: database)
    }

    private static func enrollments(_ ids: [UUID], on database: any Database) async throws -> [UUID: Enrollment] {
        guard !ids.isEmpty else {
            return [:]
        }
        let found = try await Enrollment.query(on: database).filter(\.$id ~~ Array(Set(ids))).all()
        return try Dictionary(uniqueKeysWithValues: found.map { try ($0.requireID(), $0) })
    }

    private static func evidence(for tasks: [Self], on database: any Database) async throws -> Evidence {
        guard let sql = database as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
        var evidence = Evidence()
        evidence.enrollments = try await enrollments(tasks.map(\.enrollment), on: database)
        let publications = try await PublishedStudy.query(on: database).filter(\.$id ~~ Array(Set(tasks.map(\.instrument.publicationID)))).all()
        evidence.publications = try Dictionary(uniqueKeysWithValues: publications.map { try ($0.requireID(), $0) })
        let outcomes = tasks.filter { $0.outcomeAdmission != nil }
        guard !outcomes.isEmpty else {
            return evidence
        }
        var seen: Set<UUID> = []
        let participants = outcomes.compactMap { seen.insert($0.enrollment).inserted ? evidence.enrollments[$0.enrollment] : nil }
        evidence.histories = try await ConsentCollectionTimeline.load(enrollments: participants, on: database, asOf: Date())
        let approvals = Set(outcomes.compactMap { $0.outcomeAdmission?.approval })
        evidence.approvals = try await QuestionnaireLanguageApproval.query(on: database).filter(\.$id ~~ Array(approvals)).all()
        let artifacts = outcomes.compactMap { $0.completion?.responseArtifact }
        guard !artifacts.isEmpty else {
            return evidence
        }
        // Capture and disclosure hold custody until commit.
        let lock: SQLQueryString = sql.dialect.name == "postgresql" ? "ORDER BY id FOR SHARE" : ""
        let responses = try await sql.raw("SELECT * FROM stored_artifacts WHERE id IN (\(binds: artifacts)) \(lock)")
            .all(decodingFluent: StoredArtifact.self)
        evidence.responses = try Dictionary(uniqueKeysWithValues: responses.map { try ($0.requireID(), $0) })
        return evidence
    }

    /// A disclosure holds the owner locks of the export, which include the members' enrollments. Rendering holds none and
    /// only locks response artifacts, which are immutable once they are retained.
    static func authorize(_ tasks: [Self], group: UUID, on database: any Database) async throws {
        guard database.inTransaction else { throw ServerError.forbidden }
        guard !tasks.isEmpty else {
            return
        }
        let evidence = try await evidence(for: tasks, on: database)
        for task in tasks { try task.authorize(group: group, evidence: evidence) }
    }

    private func authorize(group: UUID, evidence: Evidence) throws {
        guard let enrollmentRow = evidence.enrollments[enrollment],
              enrollmentRow.withdrawnAt == nil, enrollmentRow.$participant.id == participant,
              enrollmentRow.$study.id == instrument.studyID,
              let publication = evidence.publications[instrument.publicationID],
              publication.$study.id == instrument.studyID, publication.revision == instrument.revision,
              publication.artifactID == instrument.artifactID else { throw ServerError.forbidden }
        guard let outcome = outcomeAdmission else {
            return
        }
        guard let interval = evidence.histories[enrollment]?.first(where: {
            $0.acceptance.consentID == outcome.consent && $0.acceptance.publicationID == instrument.publicationID &&
                $0.acceptance.revision == instrument.revision
        }) else { throw ServerError.forbidden }
        let consentWindow = TaskWindow(opensAt: interval.acceptance.acceptedAt, cutoffAt: interval.end)
        guard consentWindow.admits(outcome.startedAt) else { throw ServerError.forbidden }
        try authorizeLanguage(outcome, publication: publication, approvals: evidence.approvals)
        if let completion { _ = try responseReference(completion, group: group, stored: evidence.responses[completion.responseArtifact]) }
    }

    private func authorizeLanguage(
        _ outcome: OutcomeAdmission, publication: PublishedStudy, approvals: [QuestionnaireLanguageApproval]
    ) throws {
        guard let language = LanguageTag(rawValue: outcome.language), publication.taskPlan.schedules.contains(where: {
            $0.schedule.id == schedule && $0.schedule.componentId == instrument.componentID
                && $0.questionnaireSHA256 == instrument.sha256 && $0.language == instrument.baseLanguage
                && $0.administrationLanguages.contains(language.rawValue)
        }) else { throw ServerError.forbidden }
        do {
            let approval = try TaskLanguageEvidence.approval(
                publication: publication, instrument: instrument, language: language, startedAt: outcome.startedAt, stored: approvals
            )
            guard approval == outcome.approval else { throw ServerError.forbidden }
        } catch let error as ServerError where error.status == .conflict {
            throw ServerError.forbidden
        }
    }

    private func responseReference(_ completion: Completion, group: UUID, stored: StoredArtifact?) throws -> ArtifactReference {
        guard let stored, stored.state == .retained,
              stored.ownerID == enrollment, stored.purpose == .taskResponse, stored.digest == completion.responseDigest,
              (1...FHIRValidationClient.maximumBytes).contains(stored.byteCount),
              try stored.reference().scope == .study(.init(studyID: instrument.studyID, groupID: group)) else { throw ServerError.forbidden }
        return try stored.reference()
    }

    /// The accepted response bytes, read from retained storage and checked against the receipt digest.
    func acceptedResponse(group: UUID, using artifacts: ArtifactStore) async throws -> Data? {
        guard let completion else {
            return nil
        }
        let stored = try await StoredArtifact.find(completion.responseArtifact, on: artifacts.database)
        let reference = try responseReference(completion, group: group, stored: stored)
        return try await artifacts.download(
            id: completion.responseArtifact,
            ownerID: enrollment,
            purpose: .taskResponse,
            expected: (reference.key, completion.responseDigest),
            scope: reference.scope
        )
    }
}
