// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit
import TroveAPITypes


/// One occurrence of the task store, frozen with the state it had at capture.
/// Receipts and session evidence are stored as JSON with Foundation's default date encoding; occurrence projections use
/// the wire's microsecond strings through `TaskOccurrenceStore.decode`.
struct TaskExportMember: Codable, Sendable, Equatable {
    enum Status: String, Codable, Sendable {
        case ready, completed, failed, cancelled
    }

    struct Window: Codable, Equatable {
        let start: Date
        let end: Date?
    }

    struct Subject: Codable, Equatable {
        let system: String
        let value: String
    }

    /// The accepted result of a completed occurrence.
    struct Completion: Codable, Equatable {
        let id: UUID
        let session: UUID
        let command: UUID
        let consent: UUID
        let responseArtifact: UUID
        let responseDigest: String
        let authored: String
        let version: Int64
        let acceptedAt: Date
        let startedAt: Date
        let language: String
        let approvalID: UUID
        let evidenceHashes: [String]
    }

    struct Failure: Codable, Equatable {
        let failedAt: Date
        let startedAt: Date
        let consent: UUID
        let language: LanguageTag
        let approvalID: UUID
        let evidenceHashes: [String]
    }

    let occurrence: String
    let participant: UUID
    let enrollment: UUID
    let schedule: UUID
    let instrument: PublishedStudyService.TaskInstrument
    let assignedAt: Date
    let window: Window
    let status: Status
    /// Set only on a cancelled occurrence the study released the participant from.
    let excused: Bool
    let lastModified: Date
    let completion: Completion?
    let failure: Failure?
    let identityHash: String
    /// The lifecycle interval that cancelled this occurrence, when a pause was the effective cause.
    let pauseCancellation: Range<Date>?

    /// The facts the occurrence was assigned with. A later outcome leaves them unchanged.
    var assignment: [String] {
        [occurrence, participant.uuidString, enrollment.uuidString, identityHash]
    }
}


extension TaskExportMember {
    typealias Item = Components.Schemas.ParticipantTaskOccurrence

    struct PauseHistory {
        let intervals: [Range<Date>]
        let capturedAt: Date

        static func load(study: UUID, capturedAt: Date, on database: any Database) async throws -> Self {
            let intervals = try await StudyLifecycle.completedPauses(studyID: study, on: database)
            return .init(intervals: intervals, capturedAt: capturedAt)
        }

        func cancels(_ pause: Range<Date>, window: Window) -> Bool {
            pause.upperBound <= capturedAt && (window.end.map { pause.lowerBound < $0 } ?? true)
        }
    }

    private struct State {
        let status: Status
        let excused: Bool
        let lastModified: Date
        let completion: Completion?
        var failure: Failure?
        var pauseCancellation: Range<Date>?
    }

    /// Derives the state of one occurrence row and checks it against every stored copy of its evidence.
    /// - Parameters:
    ///   - row: The occurrence joined with its enrollment and, when present, its session, completion, failure and excusal.
    ///   - enrollment: The locked enrollment of the occurrence.
    init(row: any SQLRow, study: UUID, enrollment record: Enrollment, pauses: PauseHistory, sealedCancellation: Self?) throws {
        guard let item = try? TaskOccurrenceStore.decode(row.decode(column: "projection", as: String.self)) else {
            throw ServerError.internalServerError("Stored task occurrence is unavailable")
        }
        occurrence = try row.decode(column: "id", as: String.self)
        enrollment = try row.decode(column: "enrollment_id", as: UUID.self)
        participant = try row.decode(column: "participant_id", as: UUID.self)
        guard let schedule = UUID(uuidString: item.scheduleId), let publication = UUID(uuidString: item.publicationId),
              let artifact = UUID(uuidString: item.artifactId), let component = UUID(uuidString: item.componentId) else {
            throw ServerError.forbidden
        }
        self.schedule = schedule
        instrument = .init(
            studyID: study,
            publicationID: publication,
            revision: item.revision,
            artifactID: artifact,
            componentID: component,
            baseLanguage: item.language,
            sha256: item.sha256
        )
        let assignedAt = try row.decode(column: "assigned_at", as: Date.self)
        self.assignedAt = assignedAt
        let performance = try TaskAdmission.performanceWindow(opens: item.opensAt, deadline: item.cutoffAt, enrollmentEnd: record.endsAt)
        let window = Window(start: performance.start, end: performance.end)
        self.window = window
        guard try record.requireID() == enrollment, record.$study.id == study, record.$participant.id == participant,
              item.id == occurrence, UUID(uuidString: item.enrollmentId) == enrollment,
              item.state == .assigned, item.statusReason == nil, item.resultReferences.isEmpty,
              try row.decode(column: "assigned_version", as: Int64.self) == item.version, Self.same(assignedAt, item.assignedAt),
              try row.decode(column: "publication_id", as: UUID.self) == publication,
              TaskOccurrenceID.make(enrollment: enrollment, publication: publication, schedule: schedule, due: item.dueAt) == occurrence,
              try Self.same(row.decode(column: "due_at", as: Date.self), item.dueAt),
              try Self.same(row.decode(column: "cutoff_at", as: Date?.self), item.cutoffAt)
        else { throw ServerError.forbidden }
        // The occurrence identity and window; an outcome changes only its state and version.
        identityHash = FHIRValidationClient.digest(Data([
            occurrence, item.publicationId, item.componentId, item.scheduleId, item.sha256, item.language, String(item.revision),
            String(item.opensAt.timeIntervalSinceReferenceDate), String(item.dueAt.timeIntervalSinceReferenceDate),
            item.cutoffAt.map { String($0.timeIntervalSinceReferenceDate) } ?? "none"
        ].joined(separator: "/").utf8))
        let history = (pauses, sealedCancellation)
        let state = try Self.visibleState(row: row, assignment: item, study: study, timing: (assignedAt, window), history: history)
            ?? .init(status: .ready, excused: false, lastModified: assignedAt, completion: nil)
        status = state.status
        excused = state.excused
        lastModified = state.lastModified
        completion = state.completion
        failure = state.failure
        pauseCancellation = state.pauseCancellation
    }

    static func orderedOccurrenceID(on sql: any SQLDatabase) -> SQLQueryString {
        let collation = sql.dialect.name == "sqlite" ? "BINARY" : "C"
        return "t.id COLLATE \(ident: collation)"
    }

    /// Selects every occurrence of the given enrollments with its outcome rows and its stored assignment and removal times.
    static func rows(
        study: UUID, subset: SQLQueryString, opened: SQLQueryString, limit: Int, on sql: any SQLDatabase, order: ExportOrder = .occurrence()
    ) async throws -> [any SQLRow] {
        let occurrence = orderedOccurrenceID(on: sql)
        let ordering: SQLQueryString
        let lowerBound: SQLQueryString
        var publicationColumn: SQLQueryString = ""
        var publicationJoin: SQLQueryString = ""
        switch order {
        case .occurrence(let after):
            ordering = occurrence
            lowerBound = after.map { "AND \(occurrence) > \(bind: $0)" } ?? ""
        case .prefetch(let after):
            publicationColumn = "p.artifact_id AS prefetch_artifact_id,"
            publicationJoin = "JOIN published_studies p ON p.id = t.publication_id"
            ordering = "p.artifact_id, \(occurrence)"
            lowerBound = after.map { "AND (\(ordering)) > (\(bind: $0.artifactID), \(bind: $0.occurrence))" } ?? ""
        }
        return try await sql.raw("""
            SELECT \(publicationColumn) t.id, t.enrollment_id, t.publication_id, t.due_at, t.cutoff_at, t.assigned_version, t.invalidated_version,
                   t.assigned_at, t.invalidated_at, t.projection, e.participant_id, s.id AS session_id, s.evidence,
                   \(TaskOutcomeProjection.columns), c.session_id AS completion_session_id, c.command_id, c.receipt, c.response_artifact_id,
                   f.session_id AS failure_session_id, f.receipt AS failure_receipt, x.excused_at,
                   (\(opened)) IS TRUE AS opening_selected
            FROM task_occurrences t JOIN enrollments e ON e.id = t.enrollment_id
            \(publicationJoin)
            LEFT JOIN task_sessions s ON s.task_id = t.id
            \(TaskOutcomeProjection.joins)
            WHERE e.study_id = \(bind: study) AND e.withdrawn_at IS NULL \(subset) \(lowerBound) AND (\(opened)) IS NOT FALSE
            ORDER BY \(ordering) LIMIT \(bind: limit)
            """)
            .all()
    }

    /// Database timestamps and projections both keep microseconds, but their conversions to `Date` can differ in the last bit.
    private static func same(_ stored: Date?, _ projected: Date?) -> Bool {
        switch (stored, projected) {
        case (nil, nil): true
        case let (stored?, projected?): abs(stored.timeIntervalSince(projected)) <= 0.000_001
        default: false
        }
    }

    static func subject(study: UUID, enrollment: UUID) -> Subject {
        .init(system: "urn:trove:study:" + study.uuidString.lowercased() + ":participants", value: enrollment.uuidString.lowercased())
    }

    /// Server times of different requests can come from different replicas. The change versions order the assignment
    /// before its outcome, so an outcome time earlier than the assignment time is clock skew; lastModified then
    /// states the assignment time.
    private static func changed(at instant: Date, assignedAt: Date) -> Date {
        max(instant, assignedAt)
    }

    private static func visibleState(
        row: any SQLRow,
        assignment: Item,
        study: UUID,
        timing: (assignedAt: Date, window: Window),
        history: (pauses: PauseHistory, sealedCancellation: Self?)
    ) throws -> State? {
        let (assignedAt, window) = timing
        let (pauses, sealedCancellation) = history
        let outcome = try outcomeState(row: row, assignment: assignment, study: study, assignedAt: assignedAt, window: window)
        let invalidated = try row.decode(column: "invalidated_version", as: Int64?.self)
        let removedAt = try row.decode(column: "invalidated_at", as: Date?.self)
        if let invalidated {
            let outcomeVersion = try row.decode(column: "outcome_version", as: Int64?.self)
            guard removedAt != nil, invalidated > assignment.version,
                  outcomeVersion.map({ invalidated < $0 }) ?? true else { throw ServerError.forbidden }
        }
        let due = try row.decode(column: "due_at", as: Date.self)
        let pause = pauses.intervals.first { $0.contains(due) }
        // Only individually versioned removals can record a pause or establish an earlier adoption.
        // The unversioned timestamp written by enrollment closure is independent of the pause.
        let removal = invalidated == nil ? nil : removedAt
        let storedPause: Bool
        if let removal, let pause {
            storedPause = try TroveDateTranscoder().encode(removal) == TroveDateTranscoder().encode(pause.lowerBound)
        } else {
            storedPause = false
        }

        if let pause, pauses.cancels(pause, window: window), storedPause || (removal.map { $0 > pause.lowerBound } ?? true) {
            let modified = changed(at: pause.lowerBound, assignedAt: assignedAt)
            let excusedAt: Date? = if outcome?.excused == true {
                try row.decode(column: "excused_at", as: Date.self)
            } else {
                nil
            }
            if let sealedCancellation {
                // Legacy members sealed only the effective time. Both formats require a completed pause at capture.
                let matchesSeal = sealedCancellation.pauseCancellation.map { $0 == pause } ?? (sealedCancellation.lastModified == modified)
                let earlierExcusal = excusedAt.map { $0 < pause.lowerBound } ?? false
                if matchesSeal && !earlierExcusal {
                    return .init(
                        status: .cancelled,
                        excused: false,
                        lastModified: modified,
                        completion: nil,
                        pauseCancellation: sealedCancellation.pauseCancellation
                    )
                }
            } else if outcome == nil || (excusedAt.map { $0 >= pause.lowerBound } ?? false),
                      try storedPause || row.decode(column: "session_id", as: UUID?.self) == nil {
                // A later excusal does not replace an effective pause cancellation.
                return .init(status: .cancelled, excused: false, lastModified: modified, completion: nil, pauseCancellation: pause)
            }
        }

        // A recorded pause must pass the capture and window checks above even during replay.
        // A revision adoption at or after the cutoff leaves a miss.
        guard let removal, !storedPause, window.end.map({ removal < $0 }) ?? true else {
            return outcome
        }
        if let outcome, sealedCancellation == nil {
            return outcome
        }
        return .init(status: .cancelled, excused: false, lastModified: changed(at: removal, assignedAt: assignedAt), completion: nil)
    }

    private static func outcomeState(row: any SQLRow, assignment: Item, study: UUID, assignedAt: Date, window: Window) throws -> State? {
        guard let version = try row.decode(column: "outcome_version", as: Int64?.self) else {
            return nil
        }
        let outcome = try TaskOutcomeProjection.item(from: row, at: version)
        switch outcome.state {
        case .completed:
            let completion = try Self.completion(row: row, item: assignment, version: version, study: study, window: window)
            let lastModified = changed(at: completion.acceptedAt, assignedAt: assignedAt)
            return .init(status: .completed, excused: false, lastModified: lastModified, completion: completion)
        case .failed:
            let failure = try Self.failure(row: row, item: assignment, version: version, study: study, window: window)
            let lastModified = changed(at: failure.failedAt, assignedAt: assignedAt)
            return .init(status: .failed, excused: false, lastModified: lastModified, completion: nil, failure: failure)
        case .cancelled:
            guard outcome.statusReason == .excused, try row.decode(column: "invalidated_version", as: Int64?.self) == nil
            else { throw ServerError.forbidden }
            let excusedAt = try row.decode(column: "excused_at", as: Date.self)
            // An excusal after the window ended still counts as missed.
            guard window.end.map({ excusedAt < $0 }) ?? true else {
                return nil
            }
            return .init(status: .cancelled, excused: true, lastModified: changed(at: excusedAt, assignedAt: assignedAt), completion: nil)
        case .assigned:
            throw ServerError.forbidden
        }
    }

    /// The session evidence matches the occurrence it was confirmed for.
    private static func matches(_ admission: TaskAdmission, item: Item, study: UUID, window: Window) -> Bool {
        let instrument = admission.instrument
        return instrument.studyID == study
            && instrument.publicationID.uuidString.lowercased() == item.publicationId && instrument.revision == item.revision
            && instrument.componentID.uuidString.lowercased() == item.componentId
            && instrument.artifactID.uuidString.lowercased() == item.artifactId
            && instrument.baseLanguage == item.language && instrument.sha256 == item.sha256
            && Window(start: admission.window.start, end: admission.window.end) == window
            && admission.assignmentVersion == item.version
    }

    /// The failure time, checked against its stored receipt and the session it ended.
    private static func failure(row: any SQLRow, item: Item, version: Int64, study: UUID, window: Window) throws -> Failure {
        let receipt = try JSONDecoder().decode(
            Components.Schemas.TaskFailureReceipt.self, from: Data(row.decode(column: "failure_receipt", as: String.self).utf8)
        )
        let admission = try admissionEvidence(row: row)
        let session = try row.decode(column: "session_id", as: UUID.self)
        let subject = subject(study: study, enrollment: try row.decode(column: "enrollment_id", as: UUID.self))
        let performance = TaskWindow(opensAt: window.start, cutoffAt: window.end)
        guard matches(admission, item: item, study: study, window: window),
              item.administrationLanguages.contains(admission.language.rawValue),
              admission.subjectIdentifier.system == subject.system, admission.subjectIdentifier.value == subject.value,
              performance.admits(admission.startedAt), receipt.failedAt >= admission.startedAt.flooredToSecond,
              try row.decode(column: "failure_session_id", as: UUID.self) == session,
              receipt.version == version,
              try UUID(uuidString: receipt.id) == row.decode(column: "failure_id", as: UUID.self),
              UUID(uuidString: receipt.sessionId) == session, receipt.taskId == item.id,
              performance.admits(receipt.failedAt) else { throw ServerError.forbidden }
        return .init(
            failedAt: receipt.failedAt,
            startedAt: admission.startedAt,
            consent: admission.consentID,
            language: admission.language,
            approvalID: admission.approvalID,
            evidenceHashes: try evidenceHashes(["failure_receipt", "evidence"], row: row)
        )
    }

    private static func completion(row: any SQLRow, item: Item, version: Int64, study: UUID, window: Window) throws -> Completion {
        let receipt = try JSONDecoder().decode(
            Components.Schemas.TaskCompletionReceipt.self, from: Data(row.decode(column: "receipt", as: String.self).utf8)
        )
        let admission = try admissionEvidence(row: row)
        let id = try row.decode(column: "completion_id", as: UUID.self)
        let session = try row.decode(column: "session_id", as: UUID.self)
        let subject = subject(study: study, enrollment: try row.decode(column: "enrollment_id", as: UUID.self))
        let instrument = admission.instrument
        let receiptWindow = Window(start: receipt.performanceWindow.start, end: receipt.performanceWindow.end)
        // Acceptance can follow the cutoff. The session must start in the window and before or at acceptance.
        let performance = TaskWindow(opensAt: window.start, cutoffAt: window.end)
        guard try row.decode(column: "completion_session_id", as: UUID.self) == session,
              matches(admission, item: item, study: study, window: window),
              receiptWindow == window, performance.admits(admission.startedAt), admission.startedAt <= receipt.acceptedAt,
              item.administrationLanguages.contains(admission.language.rawValue),
              UUID(uuidString: receipt.id) == id, UUID(uuidString: receipt.sessionId) == session, receipt.taskId == item.id,
              receipt.language == admission.language, UUID(uuidString: receipt.consentId) == admission.consentID,
              receipt.revision == instrument.revision, receipt.questionnaireSHA256 == instrument.sha256,
              receipt.subjectIdentifier.system == subject.system, receipt.subjectIdentifier.value == subject.value,
              admission.subjectIdentifier == receipt.subjectIdentifier else { throw ServerError.forbidden }
        return .init(
            id: id,
            session: session,
            command: try row.decode(column: "command_id", as: UUID.self),
            consent: admission.consentID,
            responseArtifact: try row.decode(column: "response_artifact_id", as: UUID.self),
            responseDigest: receipt.responseSHA256,
            authored: receipt.authored,
            version: version,
            acceptedAt: receipt.acceptedAt,
            startedAt: admission.startedAt,
            language: receipt.language.rawValue,
            approvalID: admission.approvalID,
            evidenceHashes: try evidenceHashes(["receipt", "evidence"], row: row)
        )
    }

    private static func admissionEvidence(row: any SQLRow) throws -> TaskAdmission {
        let json = try row.decode(column: "evidence", as: String.self)
        guard let admission = try? JSONDecoder().decode(TaskAdmission.self, from: Data(json.utf8)) else {
            throw ServerError.forbidden
        }
        return admission
    }

    private static func evidenceHashes(_ columns: [String], row: any SQLRow) throws -> [String] {
        try columns.map { FHIRValidationClient.digest(Data(try row.decode(column: $0, as: String.self).utf8)) }
    }
}
