// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit
import TroveAPIServer


/// Immutable evidence captured when the device starts answering the assignment, confirmed by the server at the next sync.
struct TaskAdmission: Codable, Equatable, Sendable {
    /// An open assignment, its publication and the instrument it pins.
    struct Assignment {
        let item: TaskOccurrenceStore.Item
        let publication: PublishedStudy
        let instrument: PublishedStudyService.TaskInstrument

        func window(enrollmentEnd: Date?) throws -> Components.Schemas.TaskPerformanceWindow {
            try TaskAdmission.performanceWindow(opens: item.opensAt, deadline: item.cutoffAt, enrollmentEnd: enrollmentEnd)
        }

        func approval(for language: LanguageTag) throws -> UUID {
            guard item.administrationLanguages.contains(language.rawValue) else {
                throw ServerError.conflict("The administration language has no publication approval")
            }
            return try TaskLanguageEvidence.approval(
                publication: publication, component: instrument.componentID, digest: instrument.sha256, language: language
            )
        }

        func subject(enrollmentID: UUID) throws -> Components.Schemas.TaskSubjectIdentifier {
            let subject = try StudyDataIdentifiers(studyID: instrument.studyID).subject(enrollmentID: enrollmentID)
            return .init(system: subject.system.rawValue, value: subject.value)
        }
    }

    let instrument: PublishedStudyService.TaskInstrument
    let subjectIdentifier: Components.Schemas.TaskSubjectIdentifier
    let window: Components.Schemas.TaskPerformanceWindow
    let assignmentVersion: Int64
    let consentID: UUID
    let language: LanguageTag
    let approvalID: UUID
    /// When the device started the session, within the performance window.
    let startedAt: Date

    static func performanceWindow(opens: Date, deadline: Date?, enrollmentEnd: Date?) throws -> Components.Schemas.TaskPerformanceWindow {
        let end = [deadline, enrollmentEnd].compactMap { $0 }.min()
        guard end.map({ opens < $0 }) ?? true else { throw ServerError.conflict("The task has no open performance window") }
        return .init(start: opens, end: end)
    }

    /// The occurrence's window rules: an exclusive cutoff, and no deadline without one.
    static func checkWindow(opens: Date, cutoff: Date?, now: Date) throws {
        guard TaskWindow(opensAt: opens, cutoffAt: cutoff).admits(now) else {
            throw ServerError.conflict("The task is outside its completion window")
        }
    }

    private static func assignment(task: String, store: TaskOccurrenceStore) async throws -> Assignment {
        guard
            let row = try await store.sql.raw(
                """
                SELECT t.publication_id, t.assigned_version, t.projection FROM task_occurrences t
                \(TaskOutcomeProjection.joins)
                WHERE t.id = \(bind: task) AND t.enrollment_id = \(bind: store.enrollmentID)
                  AND (t.invalidated_version IS NOT NULL OR t.invalidated_at IS NULL)
                  AND \(TaskOutcomeProjection.version) IS NULL
                """
            )
                .first()
        else { throw ServerError.conflict("The task is no longer assigned") }
        let data = try row.decode(column: "projection", as: String.self)
        let item = try TaskOccurrenceStore.decode(data)
        guard item.state == .assigned else { throw ServerError.conflict("The task is no longer assigned") }
        let publicationID = try row.decode(column: "publication_id", as: UUID.self)
        let version = try row.decode(column: "assigned_version", as: Int64.self)
        guard item.id == task, UUID(uuidString: item.enrollmentId) == store.enrollmentID,
            version == item.version, UUID(uuidString: item.publicationId) == publicationID,
            let component = UUID(uuidString: item.componentId), let schedule = UUID(uuidString: item.scheduleId),
            let publication = try await PublishedStudy.find(publicationID, on: store.database),
            publication.$study.id == store.enrollment.$study.id, publication.revision == item.revision,
            UUID(uuidString: item.artifactId) == publication.artifactID, item.bundleSha256 == publication.bundleDigest,
            TaskOccurrenceID.make(enrollment: store.enrollmentID, publication: publicationID, schedule: schedule, due: item.dueAt) == task,
            publication.taskPlan.schedules.contains(where: {
                $0.schedule.id == schedule && $0.schedule.componentId == component && $0.questionnaireSHA256 == item.sha256
                    && $0.language == item.language
            })
        else { throw ConsentCollectionTimeline.inconsistent }
        return Assignment(item: item, publication: publication, instrument: .init(
            studyID: publication.$study.id,
            publicationID: publicationID,
            revision: item.revision,
            artifactID: publication.artifactID,
            componentID: component,
            baseLanguage: item.language,
            sha256: item.sha256
        ))
    }

    /// Checks that a device time lies within the window and at most ``TaskResultEvidence/clockTolerance`` after server time.
    /// The request carrying it may arrive after the window ended.
    static func checkDeviceTime(_ instant: Date, window: Components.Schemas.TaskPerformanceWindow, now: Date) throws {
        try checkWindow(opens: window.start, cutoff: window.end, now: instant)
        try TaskResultEvidence.requireWithinCeiling(
            TroveDateTranscoder().encode(instant), at: now, refusal: TaskResultEvidence.deviceTimeBeyondCeiling
        )
    }

    /// The consent in force at a future start is not known yet. Both times are compared with the start's microsecond precision.
    private static func requireReached(_ startedAt: Date, at now: Date) throws {
        guard try startedAt <= TaskOccurrenceStore.microseconds(now) else {
            throw ServerError.conflict("Retry when the recorded session start has passed")
        }
    }

    private static func consentAtStart(_ startedAt: Date, store: TaskOccurrenceStore, now: Date) async throws
        -> ConsentCollectionTimeline.Acceptance? {
        let history = try await ConsentCollectionTimeline.load(enrollment: store.enrollment, on: store.database, asOf: now)
        return history.last { $0.acceptance.acceptedAt <= startedAt && ($0.end.map { startedAt < $0 } ?? true) }?.acceptance
    }

    private static func pausesAllowingStart(_ startedAt: Date, dueAt: Date, store: TaskOccurrenceStore) async throws -> [Range<Date>] {
        let pauses = try await StudyLifecycle.completedPauses(studyID: store.enrollment.$study.id, on: store.database)
        try TaskResultEvidence.requireOutsidePauses(
            TroveDateTranscoder().encode(startedAt),
            pauses: pauses,
            refusal: ServerError.conflict("The task session started while the study was paused")
        )
        // Due work is cancelled by the pause even before the enrollment's task feed reconciles.
        // A start recorded before the pause can still be confirmed after resume.
        for pause in pauses {
            let pauseStart = try TaskOccurrenceStore.microseconds(pause.lowerBound)
            let resume = try TaskOccurrenceStore.microseconds(pause.upperBound)
            if pauseStart <= dueAt, dueAt < resume, resume <= startedAt {
                throw ServerError.conflict("The task is no longer assigned")
            }
        }
        return pauses
    }

    /// An offline start uses the consent in force at the recorded start. Until server time reaches that start,
    /// a revision adopted in between could still replace the consent, so the confirmation waits.
    static func firstConfirmation(
        task: String, store: TaskOccurrenceStore, language: LanguageTag, startedAt: Date, now: Date
    ) async throws -> Self {
        let assignment = try await assignment(task: task, store: store)
        let instrument = assignment.instrument
        let window = try assignment.window(enrollmentEnd: store.enrollment.endsAt)
        try checkDeviceTime(startedAt, window: window, now: now)
        _ = try await pausesAllowingStart(startedAt, dueAt: assignment.item.dueAt, store: store)
        try requireReached(startedAt, at: now)
        guard let consent = try await consentAtStart(startedAt, store: store, now: now),
            consent.publicationID == instrument.publicationID,
            consent.revision == instrument.revision
        else { throw ServerError.conflict("The adopted task revision changed") }
        return try .init(
            instrument: instrument,
            subjectIdentifier: assignment.subject(enrollmentID: store.enrollmentID),
            window: window,
            assignmentVersion: assignment.item.version,
            consentID: consent.consentID,
            language: language,
            approvalID: assignment.approval(for: language),
            startedAt: startedAt
        )
    }

    func requireRecordedStart(at now: Date) throws {
        try Self.requireReached(startedAt, at: now)
    }

    /// A new outcome requires active task work and the consent in force at the recorded start.
    func checkPendingOutcome(task: String, store: TaskOccurrenceStore, now: Date) async throws -> [Range<Date>] {
        let studyID = store.enrollment.$study.id
        let lifecycle = try await StudyLifecycle.current(studyID: studyID, on: store.database, requireStored: true)
        try lifecycle.requireTaskWork()
        try requireRecordedStart(at: now)
        let assignment = try await Self.assignment(task: task, store: store)
        guard assignment.item.version == assignmentVersion, assignment.instrument == instrument,
            try assignment.subject(enrollmentID: store.enrollmentID) == subjectIdentifier,
            try assignment.window(enrollmentEnd: store.enrollment.endsAt) == window,
            try assignment.approval(for: language) == approvalID
        else {
            throw ServerError.conflict("The session evidence changed")
        }
        try Self.checkWindow(opens: window.start, cutoff: window.end, now: startedAt)
        guard let consent = try await Self.consentAtStart(startedAt, store: store, now: now),
            consent.consentID == consentID, consent.publicationID == instrument.publicationID, consent.revision == instrument.revision
        else { throw ServerError.conflict("The session consent was not in force at its start") }
        return try await Self.pausesAllowingStart(startedAt, dueAt: assignment.item.dueAt, store: store)
    }
}
