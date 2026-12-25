// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit
import Testing
import TroveAPIServer
import Vapor
import VaporTesting

@testable import TroveServer


struct PausedTaskExportTests {
    private typealias Fixture = TaskCompletionFixture
    private typealias Export = FrozenTaskExportTests

    enum Pause: CaseIterable {
        case startsAtDue, startsAfterDue, startsAfterCutoff, adoptionImmediatelyBeforePause, captureDuringPause, confirmedSession

        func start(due: Date, cutoff: Date) -> Date {
            switch self {
            case .startsAfterDue: due.addingTimeInterval(1)
            case .startsAfterCutoff: cutoff.addingTimeInterval(1)
            default: due
            }
        }
    }

    private static func seedPause(_ pause: Range<Date>, fixture: Fixture.Assignment, adoption: Date?, on sql: any SQLDatabase) async throws {
        if let adoption {
            let enrollment = try fixture.task.enrollmentId.requireId()
            try await sql.raw("""
                UPDATE task_occurrences
                SET invalidated_version = (
                    SELECT MAX(assigned_version) + 1 FROM task_occurrences WHERE enrollment_id = \(bind: enrollment)
                ), invalidated_at = \(bind: adoption)
                WHERE id = \(bind: fixture.task.id)
                """)
                .run()
        }
        try await sql.raw("UPDATE study_lifecycles SET version = 3 WHERE study_id = \(bind: fixture.study)").run()
        for (version, command, time) in [(2, "pause", pause.lowerBound), (3, "resume", pause.upperBound)] {
            try await sql.raw("""
                INSERT INTO study_lifecycle_transitions (id, study_id, version, command, reason, command_id, occurred_at)
                VALUES (\(bind: UUID()), \(bind: fixture.study), \(bind: version), \(bind: command), 'Synthetic', \(bind: UUID()),
                    \(bind: time))
                """)
                .run()
        }
    }

    private static func checkRemoval(_ task: String, recorded: Bool, on sql: any SQLDatabase) async throws {
        let stored = try await removal(task, on: sql)
        #expect((stored.time != nil) == recorded)
    }

    private static func confirmBeforePause(_ task: TaskExportMember.Item, pauseStart: Date, on app: Application) async throws {
        let startedAt = pauseStart.addingTimeInterval(-60)
        _ = try await TaskClock.$source.withValue({ startedAt }) {
            try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                try await confirmSession(task, startedAt: startedAt, on: app)
            }
        }
    }

    private static func confirmSession(_ task: TaskExportMember.Item, startedAt: Date, on app: Application) async throws
        -> Components.Schemas.TaskSession {
        try #require(task.opensAt <= startedAt)
        let language = try #require(LanguageTag(rawValue: "en-US"))
        return try await app.grove[ConsentService.self].startTaskSession(
            task: task.id, tag: "\"\(task.version)\"", session: UUID(), language: language, startedAt: startedAt
        )
    }

    private static func syncAfterPause(
        _ pause: Pause, fixture: Fixture.Assignment, resume: Date, on app: Application
    ) async throws {
        try await TaskClock.$source.withValue({ resume.addingTimeInterval(1) }) {
            try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                let task = fixture.task
                if pause == .startsAtDue {
                    let startedAt = task.dueAt.addingTimeInterval(-60)
                    let session = try await confirmSession(task, startedAt: startedAt, on: app)
                    let authored = try TroveDateTranscoder().encode(task.dueAt.addingTimeInterval(-30))
                    let response = try Fixture.response(for: session, authored: authored)
                    let accepted = try await Fixture.complete(task.id, session: session, bytes: response, on: app)
                    #expect(accepted.taskId == task.id)
                }
                let page = try await app.grove[ConsentService.self].taskPage(
                    enrollmentID: task.enrollmentId.requireId(), cursor: fixture.checkpoint, limit: 100
                )
                let invalidated = pause == .adoptionImmediatelyBeforePause || pause == .captureDuringPause
                #expect(page.invalidated.contains(task.id) == invalidated)
                if pause == .startsAtDue {
                    #expect(page.items.contains { $0.id == task.id && $0.state == .completed })
                }
            }
        }
    }

    private static func check(
        _ export: Export.Export, task: TaskExportMember.Item, cancelledAt: Date?, excused: Bool = false, missedAt: Date? = nil
    ) throws {
        let member = try #require(export.members.first { $0.bundleId == task.id })
        #expect(member.taskStatus == (cancelledAt == nil ? .ready : .cancelled))
        #expect(member.taskStatusReason == (excused ? .excused : nil))
        let lines = try FrozenStudyExportTests.lines(export.data)
        let line = try FrozenStudyExportTests.task(lines, id: task.id)
        let archivedTask = try #require(line.resources.first)
        let lastModified = try TroveDateTranscoder().encode(max(cancelledAt ?? task.assignedAt, task.assignedAt))
        #expect(archivedTask["status"]?.string == (cancelledAt == nil ? "ready" : "cancelled"))
        #expect(archivedTask["lastModified"]?.string == lastModified)
        #expect(line.resources.count == 1)
        if let end = missedAt {
            #expect(end < export.manifest.capturedAt)
            #expect(archivedTask["input"]?.array?.first?["valuePeriod"]?["end"]?.string == (try TroveDateTranscoder().encode(end)))
        }
    }

    private static func excludedTask(study: UUID, on app: Application) async throws -> String {
        let subject = "paused-export-excluded-participant"
        try await ParticipantFixtures.createParticipant(on: app.db, identityProviderId: subject)
        return try await AuthContext.$current.withValue(StudyLifecycleFixture.participant(subject)) {
            let row = try await app.grove[ParticipantEnrollmentService.self].enroll(studyId: study, invitationCode: nil)
            let enrollment = try row.requireID()
            _ = try await ClinicalEventStoreTests.acceptConsent(enrollmentID: enrollment, on: app)
            let page = try await app.grove[ConsentService.self].taskPage(enrollmentID: enrollment, cursor: nil, limit: 100)
            return try #require(page.items.first).id
        }
    }

    private static func checkReplay(_ frozen: Export.Export, bearer: String, on app: Application) async throws {
        let replay = try await app.sendRequest(.GET, frozen.path + "/download") { $0.bearerAuth(bearer) }
        #expect(replay.status == .ok)
        #expect(Data(replay.body.readableBytesView) == frozen.data)
    }

    private static func rejectReplayBeforeResume(
        study: UUID, task: TaskExportMember.Item, pause: Range<Date>, on app: Application
    ) async throws {
        try await app.db.transaction { database in
            let sql = try #require(database as? any SQLDatabase)
            let stored = try await Self.removal(task.id, on: sql)
            try #require(stored.version != nil && stored.time == pause.lowerBound)
            let scope = try ExportScope(.init(
                tasksAndQuestionnaires: true, allMeasurements: false, clinicalDocuments: false, subjectIds: [task.enrollmentId]
            ))
            let members = try await TaskExportMember.select(
                study: study, ids: [task.id], on: database, openedBy: pause.upperBound, scope: scope
            )
            let member = try #require(members.first)
            try #require(member.pauseCancellation == pause)
            let current = try #require(try await Study.find(study, on: database))
            let earlier = try await TaskExportMember.PauseHistory.load(study: study, capturedAt: pause.lowerBound, on: database)
            await #expect {
                try await TaskExportMember.check(members, study: current, scope: scope, pauses: earlier, on: database)
            } throws: {
                ($0 as? TroveServer.ServerError)?.status == .forbidden
            }
        }
    }

    private static func checkFreshCompletion(_ frozen: Export.Export, fixture: Fixture.Assignment, bearer: String, on app: Application) async throws {
        let at = frozen.manifest.capturedAt.addingTimeInterval(2)
        let path = try await Export.capture(fixture.study, at: at, app: app, scope: frozen.manifest.scope)
        let fresh = try await Export.execute(path, app: app, bearer: bearer)
        let line = try FrozenStudyExportTests.task(FrozenStudyExportTests.lines(fresh.data), id: fixture.task.id)
        #expect(line.resources.first?["status"]?.string == "completed")
        #expect(line.resources.count == 2)
        #expect(fresh.manifest.outputCount == frozen.manifest.outputCount + 1)
    }

    @Test(arguments: Pause.allCases)
    func captureBeforeParticipantSyncFreezesPauseCancellationAndPreservesMisses(pause: Pause) async throws {
        try await PublicationWorkflowFixtures.withApp(validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let fixture = try await Fixture.assign(app: app, researcher: researcher, sameDay: true)
            let task = fixture.task
            let cutoff = try #require(task.cutoffAt)
            let start = pause.start(due: task.dueAt, cutoff: cutoff)
            let resume = max(start, cutoff).addingTimeInterval(1)
            let capturedAt = pause == .captureDuringPause ? start.addingTimeInterval(1) : resume
            let adoption = pause == .adoptionImmediatelyBeforePause
                ? try TaskOccurrenceStore.microseconds(start.addingTimeInterval(-0.000_001))
                : nil
            let sql = try #require(app.db as? any SQLDatabase)
            if pause == .confirmedSession {
                try await Self.confirmBeforePause(task, pauseStart: start, on: app)
            }
            let excluded = pause == .startsAtDue ? try await Self.excludedTask(study: fixture.study, on: app) : nil
            try await Self.seedPause(start..<resume, fixture: fixture, adoption: adoption, on: sql)

            let scope = Components.Schemas.FrozenExportScope(
                tasksAndQuestionnaires: true, allMeasurements: false, clinicalDocuments: false, subjectIds: [task.enrollmentId]
            )
            let bearer = try await FrozenTaskExportTests.exporter()
            let path = try await FrozenTaskExportTests.capture(fixture.study, at: capturedAt, app: app, scope: scope)
            try await Self.checkRemoval(task.id, recorded: adoption != nil, on: sql)
            let frozen = try await FrozenTaskExportTests.execute(path, app: app, bearer: bearer)
            let missed = pause == .startsAfterDue || pause == .startsAfterCutoff
            try Self.check(frozen, task: task, cancelledAt: pause == .startsAtDue ? start : adoption, missedAt: missed ? cutoff : nil)
            if let excluded {
                #expect(!frozen.members.contains { $0.bundleId == excluded })
            }

            try await Self.syncAfterPause(pause, fixture: fixture, resume: resume, on: app)
            try await Self.checkReplay(frozen, bearer: bearer, on: app)
            if pause == .captureDuringPause {
                try await Self.rejectReplayBeforeResume(study: fixture.study, task: task, pause: start..<resume, on: app)
            }
            if pause == .startsAtDue {
                try await Self.checkFreshCompletion(frozen, fixture: fixture, bearer: bearer, on: app)
            }
        }
    }
}


extension PausedTaskExportTests {
    enum EnrollmentEnd: CaseIterable {
        case syncedDuringPause, syncedAfterResume, expiredBeforePause
    }

    enum Excusal: CaseIterable {
        case beforePause, afterResume, afterCutoff
    }

    private static func reconcile(_ fixture: Fixture.Assignment, at time: Date, on app: Application) async throws {
        let id = try fixture.task.enrollmentId.requireId()
        let repository = app.grove[ConsentService.self].repository
        try await app.db.transaction { database in
            let enrollment = try await repository.lockEnrollment(id: id, on: database)
            let study = try #require(try await Study.find(fixture.study, on: database))
            let store = try TaskOccurrenceStore(
                on: database,
                enrollment: enrollment,
                context: ClinicalEventStoreTests.participant.auditContext,
                scope: .study(studyID: fixture.study, groupID: study.$group.id),
                horizonDays: TaskAssignmentSettings.defaultHorizonDays
            )
            _ = try await store.reconcile(now: time)
        }
    }

    private static func removal(_ task: String, on sql: any SQLDatabase) async throws -> (time: Date?, version: Int64?) {
        let row = try #require(try await sql.raw("""
            SELECT invalidated_at, invalidated_version FROM task_occurrences WHERE id = \(bind: task)
            """)
            .first())
        return try (row.decode(column: "invalidated_at", as: Date?.self), row.decode(column: "invalidated_version", as: Int64?.self))
    }

    /// The enrollment end leaves the stream open, so a sync after it still records the pause as the cancellation.
    @Test(arguments: EnrollmentEnd.allCases)
    func enrollmentEndDuringOrAfterPauseKeepsTheSameEffectiveCancellation(moment: EnrollmentEnd) async throws {
        try await PublicationWorkflowFixtures.withApp(validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let fixture = try await Fixture.assign(app: app, researcher: researcher, sameDay: true)
            let task = fixture.task
            let enrollment = try task.enrollmentId.requireId()
            let end = task.dueAt.addingTimeInterval(moment == .expiredBeforePause ? -10 : 10)
            let resume = task.dueAt.addingTimeInterval(20)
            let cutoff = try #require(task.cutoffAt)
            try #require(task.opensAt < end && end < cutoff)
            let sql = try #require(app.db as? any SQLDatabase)
            try await sql.raw("UPDATE enrollments SET ends_at = \(bind: end) WHERE id = \(bind: enrollment)").run()
            try await Self.seedPause(task.dueAt..<resume, fixture: fixture, adoption: nil, on: sql)
            let syncAt = (moment == .syncedAfterResume ? resume : end).addingTimeInterval(1)
            if moment != .syncedAfterResume {
                try await Self.reconcile(fixture, at: syncAt, on: app)
            }
            let bearer = try await Export.exporter()
            let path = try await Export.capture(fixture.study, at: resume, app: app)
            let frozen = try await Export.execute(path, app: app, bearer: bearer)
            if moment == .syncedAfterResume {
                #expect(try await Self.removal(task.id, on: sql).time == nil)
                try await Self.reconcile(fixture, at: syncAt, on: app)
            }
            let stored = try await Self.removal(task.id, on: sql)
            #expect(abs(try #require(stored.time).timeIntervalSince(task.dueAt)) < 0.000_01 && stored.version != nil)

            let freshPath = try await Export.capture(fixture.study, at: resume.addingTimeInterval(2), app: app)
            let fresh = try await Export.execute(freshPath, app: app, bearer: bearer)
            for export in [frozen, fresh] {
                let missed = moment == .expiredBeforePause
                try Self.check(export, task: task, cancelledAt: missed ? nil : task.dueAt, missedAt: missed ? end : nil)
            }
            try await Self.checkReplay(frozen, bearer: bearer, on: app)
        }
    }

    @Test
    func revisionAdoptionKeepsTheEarlierPauseInFreshAndFrozenExports() async throws {
        try await PublicationWorkflowFixtures.withApp(validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let fixture = try await Fixture.assign(app: app, researcher: researcher, dueOnEnrollment: true)
            let task = fixture.task
            let resume = max(task.opensAt, task.dueAt.addingTimeInterval(0.000_001))
            try #require(resume < Date() && task.cutoffAt == nil)
            let sql = try #require(app.db as? any SQLDatabase)
            try await Self.seedPause(task.dueAt..<resume, fixture: fixture, adoption: nil, on: sql)
            let bearer = try await Export.exporter()
            let path = try await Export.capture(fixture.study, at: resume, app: app)
            let frozen = try await Export.execute(path, app: app, bearer: bearer)

            try await Fixture.publish(studyID: fixture.study, app: app, researcher: researcher)
            let enrollment = try task.enrollmentId.requireId()
            let consent = try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                try await ClinicalEventStoreTests.acceptConsent(enrollmentID: enrollment, on: app, revision: task.revision + 1)
            }
            #expect(consent.revision == task.revision + 1)
            let stored = try await Self.removal(task.id, on: sql)
            #expect(try #require(stored.time) > max(resume, task.assignedAt))
            #expect(try #require(stored.version) > task.version)

            let fresh = try await Export.execute(try await Export.create(fixture.study, app: app, bearer: bearer), app: app, bearer: bearer)
            for export in [frozen, fresh] {
                try Self.check(export, task: task, cancelledAt: task.dueAt)
                #expect(export.manifest.codebook.contains { $0.contains("study pause or revision adoption") })
            }
            try await Self.checkReplay(frozen, bearer: bearer, on: app)
        }
    }

    @Test(arguments: Excusal.allCases)
    func lateExcusalKeepsPriorPauseAndEarlierExcusalTakesPrecedence(excusal: Excusal) async throws {
        try await PublicationWorkflowFixtures.withApp(validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let fixture = try await Fixture.assign(app: app, researcher: researcher, sameDay: true)
            let task = fixture.task
            let cutoff = try #require(task.cutoffAt)
            let earlier = excusal == .beforePause
            let resume = (excusal == .afterCutoff ? cutoff : task.dueAt).addingTimeInterval(1)
            let at = earlier ? task.dueAt.addingTimeInterval(-1) : resume.addingTimeInterval(1)
            try #require(excusal != .afterResume || at < cutoff)
            let sql = try #require(app.db as? any SQLDatabase)
            try await Self.seedPause(task.dueAt..<resume, fixture: fixture, adoption: nil, on: sql)
            let bearer = try await Export.exporter()
            let frozen = if earlier {
                nil as Export.Export?
            } else {
                try await Export.execute(try await Export.capture(fixture.study, at: resume, app: app), app: app, bearer: bearer)
            }

            let excused = try await TaskClock.$source.withValue({ at }) {
                try await AuthContext.$current.withValue(Export.exportActor()) {
                    try await app.grove[ConsentService.self].excuseTask(studyID: fixture.study, task: task.id, tag: "\"\(task.version)\"")
                }
            }
            #expect(excused.statusReason == .excused)
            let path = try await Export.capture(fixture.study, at: resume.addingTimeInterval(2), app: app)
            let fresh = try await Export.execute(path, app: app, bearer: bearer)
            try Self.check(fresh, task: task, cancelledAt: earlier ? at : task.dueAt, excused: earlier)
            if let frozen {
                try Self.check(frozen, task: task, cancelledAt: task.dueAt)
                try await Self.checkReplay(frozen, bearer: bearer, on: app)
            }
        }
    }
}
