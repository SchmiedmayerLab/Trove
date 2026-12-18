// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit
import Testing
import TroveAPIServer
import VaporTesting


@testable import TroveServer


struct StudyLifecycleTests {
    private typealias Fixture = TaskCompletionFixture
    private typealias Lifecycle = StudyLifecycleFixture

    @Test
    func commandsApplyOnlyToTheStatesThatAllowThem() throws {
        let start = StudyLifecycle(studyID: UUID(), version: 1)
        let now = Date()
        #expect(throws: ServerError.self) { try start.applying(.resume, at: now) }
        #expect(throws: ServerError.self) { try start.applying(.archive, at: now) }
        let paused = try start.applying(.pause, at: now)
        #expect(paused.version == 2 && paused.isPaused && !paused.recruits)
        #expect(throws: ServerError.self) { try paused.applying(.pause, at: now) }
        let closed = try paused.applying(.closeDataCollection, at: now)
        #expect(!closed.collectsData && !closed.isPaused && closed.recruitmentClosedAt == now)
        for command in [StudyLifecycle.Command.pause, .resume, .closeRecruitment, .closeDataCollection] {
            #expect(throws: ServerError.self) { try closed.applying(command, at: now) }
        }
        let archived = try closed.applying(.archive, at: now)
        for command in StudyLifecycle.Command.allCases {
            #expect(throws: ServerError.self) { try archived.applying(command, at: now) }
        }
        let recruitmentClosed = try start.applying(.closeRecruitment, at: now)
        #expect(!recruitmentClosed.recruits && recruitmentClosed.collectsData)
        #expect(throws: ServerError.self) { try recruitmentClosed.applying(.closeRecruitment, at: now) }
    }

    /// Each transition advances the version, is audited and replays exactly; stale, reused and invalid commands change nothing.
    @Test
    func transitionsAreVersionedAuditedAndReplayable() async throws {
        try await PublicationWorkflowFixtures.withApp(validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let study = try await Fixture.assign(app: app, researcher: researcher).study
            let initial = try await Lifecycle.history(study, researcher: researcher, on: app)
            #expect(initial.state.version == 1 && initial.state.execution == .active && initial.transitions.isEmpty)
            let key = UUID()
            let paused = try await Lifecycle.send(.pause, study: study, tag: initial.state.stateTag, researcher: researcher, on: app, key: key)
            try #require(paused.status == .created)
            let receipt = try Fixture.decode(Components.Schemas.StudyLifecycleTransitionReceipt.self, from: paused)
            #expect(receipt.state.version == 2 && receipt.state.execution == .paused && receipt.transition.policyReference == "Protocol 4.2")
            let replay = try await Lifecycle.send(.pause, study: study, tag: initial.state.stateTag, researcher: researcher, on: app, key: key)
            #expect(replay.status == .ok)
            #expect(try Fixture.decode(Components.Schemas.StudyLifecycleTransitionReceipt.self, from: replay).transition == receipt.transition)
            let reused = try await Lifecycle.send(
                .pause, study: study, tag: initial.state.stateTag, researcher: researcher, on: app, key: key, reason: "Another reason"
            )
            #expect(reused.status == .conflict)
            let stale = try await Lifecycle.send(.resume, study: study, tag: initial.state.stateTag, researcher: researcher, on: app)
            #expect(stale.status == .preconditionFailed)
            let invalid = try await Lifecycle.send(.archive, study: study, tag: receipt.state.stateTag, researcher: researcher, on: app)
            #expect(invalid.status == .conflict)
            for command in [Components.Schemas.StudyLifecycleCommand.resume, .closeRecruitment, .closeDataCollection, .archive] {
                try await Lifecycle.apply(command, study: study, researcher: researcher, on: app)
            }
            let history = try await Lifecycle.history(study, researcher: researcher, on: app)
            #expect(history.state.version == 6 && history.state.archived && history.state.execution == .closed)
            #expect(history.transitions.map(\.command) == [.archive, .closeDataCollection, .closeRecruitment, .resume, .pause])
            #expect(history.transitions.map(\.version) == [6, 5, 4, 3, 2])
            let sql = try #require(app.db as? any SQLDatabase)
            let audits = try await sql.raw("SELECT target_version FROM audit_events WHERE action = 'study.lifecycle.changed'").all()
            #expect(audits.count == 5)
            let page = try await app.sendRequest(.GET, "\(apiBasePath)/studies/\(study)/lifecycle-transitions?limit=2&before=5") {
                $0.bearerAuth(researcher)
            }
            let older = try Fixture.decode(Components.Schemas.StudyLifecycleHistory.self, from: page)
            #expect(older.transitions.map(\.version) == [4, 3] && older.nextBefore == 3)
        }
    }

    /// A failed audit write records no transition and leaves the state version unchanged.
    @Test
    func auditFailureLeavesTheLifecycleUnchanged() async throws {
        try await PublicationWorkflowFixtures.withApp(validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let study = try await Fixture.assign(app: app, researcher: researcher).study
            try await Fixture.failAudit(.studyLifecycleChanged, on: app)
            let tag = try await Lifecycle.history(study, researcher: researcher, on: app).state.stateTag
            let response = try await Lifecycle.send(.pause, study: study, tag: tag, researcher: researcher, on: app)
            #expect(response.status.code >= 500)
            let after = try await Lifecycle.history(study, researcher: researcher, on: app)
            #expect(after.state.version == 1 && after.state.execution == .active && after.transitions.isEmpty)
        }
    }

    /// A pause stops enrollment and task work; resuming restarts task work.
    @Test
    func pauseFencesEnrollmentAndTaskWork() async throws {
        try await PublicationWorkflowFixtures.withApp(validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let assignment = try await Fixture.assign(app: app, researcher: researcher)
            try await Lifecycle.apply(.pause, study: assignment.study, researcher: researcher, on: app)
            _ = try await ParticipantFixtures.createParticipant(on: app.db, identityProviderId: "second-participant")
            try await AuthContext.$current.withValue(Lifecycle.participant("second-participant")) {
                #expect(await Fixture.refuses(.conflict) {
                    try await app.grove[ParticipantEnrollmentService.self].enroll(studyId: assignment.study, invitationCode: nil)
                })
            }
            try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                let service = app.grove[ConsentService.self]
                let tag = "\"\(assignment.task.version)\""
                let english = try #require(LanguageTag(rawValue: "en-US"))
                #expect(await Fixture.refuses(.conflict) {
                    try await service.startTaskSession(task: assignment.task.id, tag: tag, language: english)
                })
                let enrollment = try assignment.task.enrollmentId.requireId()
                let delta = try await service.taskPage(enrollmentID: enrollment, cursor: assignment.checkpoint, limit: 100)
                #expect(delta.items.isEmpty && delta.invalidated.isEmpty)
                let listed = try await app.grove[ParticipantEnrollmentService.self].listParticipantEnrollments()
                #expect(try await Components.Schemas.EnrollmentResponse.list(listed, on: app.db).map(\.studyExecution) == [.paused])
            }
            try await Lifecycle.apply(.resume, study: assignment.study, researcher: researcher, on: app)
            try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                _ = try await Fixture.start(assignment.task, on: app)
            }
        }
    }

    /// Replaying a committed completion after a pause returns its original receipt.
    @Test
    func pausedStudyReplaysAnAcceptedCompletion() async throws {
        try await PublicationWorkflowFixtures.withApp(validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let assignment = try await Fixture.assign(app: app, researcher: researcher)
            let owner = try await Fixture.token()
            let session = try await Fixture.startHTTPSession(assignment.task, owner: owner, language: "en-US", on: app)
            let bytes = try Fixture.response(for: session)
            let command = UUID()
            let first = try await Fixture.completeHTTP(assignment.task.id, session: session, bytes: bytes, bearer: owner, command: command, on: app)
            try #require(first.status == .ok)
            try await Lifecycle.apply(.pause, study: assignment.study, researcher: researcher, on: app)
            let replay = try await Fixture.completeHTTP(assignment.task.id, session: session, bytes: bytes, bearer: owner, command: command, on: app)
            #expect(replay.status == .ok)
            let receipt = try Fixture.decode(Components.Schemas.TaskCompletionReceipt.self, from: first)
            #expect(try Fixture.decode(Components.Schemas.TaskCompletionReceipt.self, from: replay) == receipt)
            let another = try await Fixture.completeHTTP(assignment.task.id, session: session, bytes: bytes, bearer: owner, command: UUID(), on: app)
            #expect(another.status == .conflict)
        }
    }

    @Test
    func missingPublishedLifecycleDoesNotAuthorizeWorkOrRestoreActiveState() async throws {
        try await PublicationWorkflowFixtures.withApp(validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let assignment = try await Fixture.assign(app: app, researcher: researcher)
            let lifecycle = try await Lifecycle.history(assignment.study, researcher: researcher, on: app)
            let sql = try #require(app.db as? any SQLDatabase)
            try await sql.raw("DELETE FROM study_lifecycles WHERE study_id = \(bind: assignment.study)").run()
            let enrollment = try assignment.task.enrollmentId.requireId()
            let owner = try await Fixture.token()
            try await app.test(
                .GET,
                "\(apiBasePath)/participant/enrollments/\(enrollment)/consent-presentation?locale=en-US",
                beforeRequest: { $0.bearerAuth(owner) }
            ) { #expect($0.status == .internalServerError) }
            let transition = try await Lifecycle.send(
                .pause, study: assignment.study, tag: lifecycle.state.stateTag, researcher: researcher, on: app
            )
            #expect(transition.status == .internalServerError)
            #expect(try await sql.raw("SELECT study_id FROM study_lifecycles WHERE study_id = \(bind: assignment.study)").all().isEmpty)
        }
    }

    /// Work due during the pause is removed only when its session has not started.
    @Test(arguments: [false, true])
    func resumeRetainsOnlyStartedWorkDueWhilePaused(started: Bool) async throws {
        try await PublicationWorkflowFixtures.withApp(validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let assignment = try await Fixture.assign(app: app, researcher: researcher)
            let enrollment = try assignment.task.enrollmentId.requireId()
            let snapshot = try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                try await app.grove[ConsentService.self].taskPage(enrollmentID: enrollment, cursor: nil, limit: 100)
            }
            let start = assignment.task.dueAt.addingTimeInterval(-60)
            let end = assignment.task.dueAt.addingTimeInterval(60)
            if started {
                let owner = try await Fixture.token()
                _ = try await Fixture.startHTTPSession(assignment.task, owner: owner, language: "en-US", on: app)
            }
            // A completed pause spanning the first assignment's due time, with the transitions the service would record.
            let sql = try #require(app.db as? any SQLDatabase)
            try await sql.raw("UPDATE study_lifecycles SET version = 3 WHERE study_id = \(bind: assignment.study)").run()
            for (version, command, instant) in [(Int64(2), "pause", start), (Int64(3), "resume", end)] {
                try await sql.raw("""
                    INSERT INTO study_lifecycle_transitions (id, study_id, version, command, reason, command_id, occurred_at)
                    VALUES (\(bind: UUID()), \(bind: assignment.study), \(bind: version), \(bind: command), 'Synthetic', \(bind: UUID()),
                        \(bind: instant))
                    """)
                    .run()
            }
            let paused = Set(snapshot.items.filter { $0.dueAt >= start && $0.dueAt < end }.map(\.id))
            try #require(paused.contains(assignment.task.id))
            let cancelled = started ? paused.subtracting([assignment.task.id]) : paused
            try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                let service = app.grove[ConsentService.self]
                let delta = try await service.taskPage(enrollmentID: enrollment, cursor: assignment.checkpoint, limit: 100)
                #expect(Set(delta.invalidated) == cancelled)
                let after = try await service.taskPage(enrollmentID: enrollment, cursor: nil, limit: 100)
                let retained = Set(after.items.filter { $0.dueAt >= start && $0.dueAt < end }.map(\.id))
                #expect(retained == paused.subtracting(cancelled))
                #expect(Set(after.items.map(\.id)).isSuperset(of: Set(snapshot.items.map(\.id)).subtracting(cancelled)))
            }
        }
    }

    /// Closing data collection ends task work, consent, revision adoption, excusal, recruitment and publication.
    @Test
    func closingDataCollectionEndsParticipation() async throws {
        try await PublicationWorkflowFixtures.withApp(validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let assignment = try await Fixture.assign(app: app, researcher: researcher)
            try await Lifecycle.apply(.closeDataCollection, study: assignment.study, researcher: researcher, on: app)
            let enrollment = try assignment.task.enrollmentId.requireId()
            try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                try await Self.expectClosedForParticipant(assignment, enrollment: enrollment, on: app)
            }
            let editor = try await Fixture.editor()
            let excusal = try await app.sendRequest(.POST, "\(apiBasePath)/studies/\(assignment.study)/tasks/\(assignment.task.id)/excusal") {
                $0.bearerAuth(editor)
                $0.headers.replaceOrAdd(name: "If-Match", value: "\"\(assignment.task.version)\"")
            }
            #expect(excusal.status == .conflict)
            let current = try #require(try await Study.find(assignment.study, on: app.db))
            let validation = try await app.sendRequest(.POST, "\(apiBasePath)/studies/\(assignment.study)/draft/validations") { request in
                request.bearerAuth(researcher)
                request.headers.replaceOrAdd(name: "If-Match", value: "\"\(current.draftRevision)\"")
            }
            try #require(validation.status == .created)
            let report = try Fixture.decode(Components.Schemas.StudyDraftValidation.self, from: validation)
            let candidate = try #require(report.candidate)
            let published = try await app.sendRequest(.POST, "\(apiBasePath)/studies/\(assignment.study)/publish") { request in
                request.bearerAuth(researcher)
                request.headers.replaceOrAdd(name: "If-Match", value: "\"\(report.draftRevision)\"")
                try request.encodeJSONBody(Components.Schemas.StudyPublicationInput(validationId: candidate.id))
            }
            #expect(published.status == .conflict)
            try await Lifecycle.apply(.archive, study: assignment.study, researcher: researcher, on: app)
            let draft = try #require(try await Study.find(assignment.study, on: app.db))
            let edit = try await app.sendRequest(.PATCH, "\(apiBasePath)/studies/\(assignment.study)") { request in
                request.bearerAuth(researcher)
                request.headers.replaceOrAdd(name: "If-Match", value: "\"\(draft.draftRevision)\"")
                try request.encodeJSONBody(["icon": "star"])
            }
            #expect(edit.status == .conflict)
        }
    }
}


extension StudyLifecycleTests {
    private static func expectClosedForParticipant(_ assignment: Fixture.Assignment, enrollment: UUID, on app: Application) async throws {
        let service = app.grove[ConsentService.self]
        let english = try #require(LanguageTag(rawValue: "en-US"))
        #expect(await Fixture.refuses(.conflict) {
            try await service.startTaskSession(task: assignment.task.id, tag: "\"\(assignment.task.version)\"", language: english)
        })
        let closure = try await service.taskPage(enrollmentID: enrollment, cursor: assignment.checkpoint, limit: 100)
        #expect(closure.items.isEmpty && closure.invalidated.contains(assignment.task.id))
        #expect(try await service.taskPage(enrollmentID: enrollment, cursor: nil, limit: 100).items.isEmpty)
        #expect(await Fixture.refuses(.conflict) { try await service.getPresentation(enrollmentId: enrollment, locale: "en-US") })
        try await PublishedStudyFixtures.createPublishedStudy(on: app.db, studyId: assignment.study, revision: assignment.task.revision + 1)
        #expect(try await service.revisionOffer(enrollmentID: enrollment).offeredRevision == nil)
        let listed = try await app.grove[ParticipantEnrollmentService.self].listParticipantEnrollments()
        #expect(try await Components.Schemas.EnrollmentResponse.list(listed, on: app.db).map(\.studyExecution) == [.closed])
        let browse = try await app.grove[PublishedStudyService.self].browseStudies(studyId: assignment.study)
        let states = try await StudyLifecycle.states(of: [assignment.study], on: app.db)
        let items = try browse.map { try Components.Schemas.PublishedStudyListItem($0, lifecycle: states[assignment.study]) }
        #expect(!items.isEmpty && items.allSatisfy { !$0.recruiting })
    }
}
