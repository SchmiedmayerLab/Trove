// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit
import Testing
import TroveAPIServer
import VaporTesting


@testable import TroveServer


/// The receipt of a completion made while another completion is in flight.
private actor ReceiptBox {
    private(set) var receipt: Components.Schemas.TaskCompletionReceipt?

    func set(_ receipt: Components.Schemas.TaskCompletionReceipt) {
        self.receipt = receipt
    }
}


struct ParticipantTaskCompletionTests {
    private typealias Fixture = TaskCompletionFixture

    @Test
    func completionLeavesRoomForTheEnrollmentClosureVersion() throws {
        let maximum = Int64.max / 2
        #expect(try TaskReceiptTransaction.nextVersion(after: maximum - 1) == maximum)
        #expect(throws: ServerError.self) { try TaskReceiptTransaction.nextVersion(after: maximum) }
    }

    @Test
    func acceptedPeriodPreservesAnAbsentEndAndTheEarlierFiniteEnd() throws {
        let start = Date(timeIntervalSince1970: 0)
        let deadline = start.addingTimeInterval(60)
        let enrollmentEnd = start.addingTimeInterval(30)
        func check(policy: Date?, enrollment: Date?, expected: Date?) throws {
            let window = try TaskAdmission.performanceWindow(opens: start, deadline: policy, enrollmentEnd: enrollment)
            let object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(window)) as? [String: Any])
            #expect(window.start == start && window.end == expected)
            #expect(object.keys.contains("start") && object.keys.contains("end") == (expected != nil))
        }
        try check(policy: nil, enrollment: nil, expected: nil)
        try check(policy: deadline, enrollment: nil, expected: deadline)
        try check(policy: nil, enrollment: enrollmentEnd, expected: enrollmentEnd)
        try check(policy: deadline, enrollment: enrollmentEnd, expected: enrollmentEnd)
    }

    /// Nothing is recorded, and the app sends the same command and response again.
    @Test(arguments: StorageFault.allCases)
    func aResponseTheStorageDidNotKeepCanBeSentAgain(fault: StorageFault) async throws {
        let storage = ConsentEvidenceStorage()
        try await PublicationWorkflowFixtures.withApp(storageProvider: storage, validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let task = try await Fixture.assign(app: app, researcher: researcher).task
            let owner = try await Fixture.token()
            let session = try await Fixture.startHTTPSession(task, owner: owner, language: "en-US", on: app)
            let response = try Fixture.response(for: session)
            let command = UUID()
            await storage.failNextUpload(fault)
            for status in [HTTPResponseStatus.serviceUnavailable, .ok, .ok] {
                let completed = try await Fixture.completeHTTP(
                    task.id, session: session, bytes: response, bearer: owner, command: command, on: app
                )
                #expect(completed.status == status)
                #expect(try await Fixture.count("task_completions", on: app) == (status == .ok ? 1 : 0))
            }
        }
    }

    @Test
    func completionWindowIsHalfOpenAndOpenEndedWithoutAnEnd() throws {
        let opens = Date(timeIntervalSince1970: 100)
        let cutoff = opens.addingTimeInterval(5)
        try TaskAdmission.checkWindow(opens: opens, cutoff: cutoff, now: opens)
        try TaskAdmission.checkWindow(opens: opens, cutoff: cutoff, now: cutoff.addingTimeInterval(-0.001))
        #expect(throws: ServerError.self) { try TaskAdmission.checkWindow(opens: opens, cutoff: cutoff, now: cutoff) }
        #expect(throws: ServerError.self) { try TaskAdmission.checkWindow(opens: opens, cutoff: nil, now: opens.addingTimeInterval(-1)) }
        try TaskAdmission.checkWindow(opens: opens, cutoff: nil, now: opens.addingTimeInterval(100 * 365 * 86_400))
    }

    /// The occurrence offers only the approved administration languages and carries the published schedule's reminder
    /// setting and reminder time.
    @Test(arguments: [(false, nil), (true, nil), (true, Components.Schemas.ScheduleTime(hour: 7, minute: 45))])
    func occurrenceCarriesApprovedLanguagesAndReminder(notify: Bool, reminder: Components.Schemas.ScheduleTime?) async throws {
        try await PublicationWorkflowFixtures.withApp(validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let assignment = try await Fixture.assign(app: app, researcher: researcher, notify: notify, reminder: reminder)
            #expect(Set(assignment.task.administrationLanguages) == ["en-US", "de"] && assignment.task.notification == notify)
            #expect(assignment.task.reminderTime == reminder)
            // The device verifies the downloaded bundle against the digest of the revision the occurrence pins.
            let owner = try await Fixture.token()
            let bundle = try await app.sendRequest(
                .GET, "\(apiBasePath)/participant/studies/\(assignment.study)/\(assignment.task.revision)/bundle"
            ) { $0.bearerAuth(owner) }
            try #require(bundle.status == .ok)
            #expect(FHIRValidationClient.digest(Data(bundle.body.readableBytesView)) == assignment.task.bundleSha256)
            let studies = try await app.sendRequest(.GET, "\(apiBasePath)/participant/studies") { $0.bearerAuth(owner) }
            let listed = try studies.content.decode([Components.Schemas.PublishedStudyListItem].self)
            #expect(listed.first { $0.studyId == assignment.study.uuidString }?.bundleSha256 == assignment.task.bundleSha256)
            try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                let french = try #require(LanguageTag(rawValue: "fr"))
                #expect(await Fixture.refuses(.conflict) {
                    try await app.grove[ConsentService.self].startTaskSession(
                        task: assignment.task.id, tag: "\"\(assignment.task.version)\"", language: french
                    )
                })
                let session = try await Fixture.start(assignment.task, on: app, language: "de")
                _ = try await Fixture.complete(assignment.task.id, session: session, bytes: Fixture.response(for: session), on: app)
                let snapshot = try await app.grove[ConsentService.self].taskPage(
                    enrollmentID: assignment.task.enrollmentId.requireId(), cursor: nil, limit: 100
                )
                let completed = try #require(snapshot.items.first { $0.id == assignment.task.id })
                #expect(completed.notification == notify && completed.reminderTime == reminder)
                #expect(completed.administrationLanguages == assignment.task.administrationLanguages)
            }
        }
    }

    /// Exact replay returns the original receipt; an altered replay and a new command for the same occurrence conflict.
    @Test(arguments: [false, true])
    func exactReplayReturnsTheReceiptAndAlteredReplayConflicts(withWriterContext: Bool) async throws {
        try await PublicationWorkflowFixtures.withApp(validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let assignment = try await Fixture.assign(app: app, researcher: researcher)
            try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                try await Self.checkReplay(assignment, withWriterContext: withWriterContext, on: app)
            }
        }
    }

    /// A failed audit write rolls back the response, receipt and occurrence change together.
    @Test
    func auditFailureRollsBackTheCompletion() async throws {
        try await PublicationWorkflowFixtures.withApp(validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let assignment = try await Fixture.assign(app: app, researcher: researcher)
            try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                try await Self.checkAuditRollback(assignment, on: app)
            }
        }
    }

    /// Two devices with their own commands and response bytes: one completion is accepted, and the stream shows it.
    @Test
    func twoClientsRacingCompletionProduceOneAcceptedResult() async throws {
        let storage = PublicationStorage()
        try await PublicationWorkflowFixtures.withApp(storageProvider: storage, validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let assignment = try await Fixture.assign(app: app, researcher: researcher)
            try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                let session = try await Self.raceLanguageSelection(assignment.task, on: app)
                let receipt = try await Self.raceCompletion(assignment.task, session: session, storage: storage, on: app)
                try await Self.checkCompletedStream(assignment, receipt: receipt, session: session, on: app)
            }
        }
    }

    @Test
    func withdrawalWhileStagingCannotAcceptTheCheckedResponse() async throws {
        let storage = PublicationStorage()
        try await PublicationWorkflowFixtures.withApp(storageProvider: storage, validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let assignment = try await Fixture.assign(app: app, researcher: researcher)
            try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                let session = try await Fixture.start(assignment.task, on: app)
                let bytes = try Fixture.response(for: session)
                let enrollment = try assignment.task.enrollmentId.requireId()
                await storage.afterNextUpload {
                    _ = try await app.grove[ParticipantEnrollmentService.self].withdraw(enrollmentId: enrollment)
                }
                #expect(await Fixture.refuses(.conflict) { try await Fixture.complete(assignment.task.id, session: session, bytes: bytes, on: app) })
                #expect(try await Fixture.count("task_completions", on: app) == 0)
                let sql = try #require(app.db as? any SQLDatabase)
                #expect(try await sql.raw("SELECT id FROM stored_artifacts WHERE purpose = 'taskResponse' AND state = 'ready'").all().count == 1)
                #expect(await Fixture.refuses(.conflict) { try await Fixture.complete(assignment.task.id, session: session, bytes: bytes, on: app) })
            }
        }
    }

    /// Adoption removes future-due occurrences from sync, but sessions started in an already-open same-day window
    /// can still complete under their original consent. A first start under the new consent cannot claim the old occurrence.
    @Test(arguments: [false, true])
    func revisionAdoptionAdmitsTheStartedSessionOfTheEarlierRevision(offline: Bool) async throws {
        try await PublicationWorkflowFixtures.withApp(validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let assignment = try await Fixture.assign(app: app, researcher: researcher, finite: true, sameDay: true)
            try await Fixture.publish(studyID: assignment.study, app: app, researcher: researcher)
            try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                try await Self.checkRevisionAdoption(assignment, offline: offline, on: app)
            }
        }
    }

    /// The accepted receipt survives a later revision adoption; the completed occurrence keeps its outcome.
    @Test(arguments: [false, true])
    func ownedHTTPCompletionAndForeignReplay(finite: Bool) async throws {
        try await PublicationWorkflowFixtures.withApp(validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let assignment = try await Fixture.assign(app: app, researcher: researcher, finite: finite)
            _ = try await ParticipantFixtures.createParticipant(on: app.db, identityProviderId: "foreign-participant")
            try await Self.checkOwnedHTTPCompletion(assignment, finite: finite, on: app)
        }
    }

    @Test
    func unknownParticipantCannotReadAnOccurrenceThroughCompletion() async throws {
        try await TestApp.withApp(token: .participant(subject: "other-participant")) { app, bearer in
            _ = try await ParticipantFixtures.createParticipant(on: app.db, identityProviderId: "other-participant")
            let path = "\(apiBasePath)/participant/tasks/\(String(repeating: "a", count: 64))/completion"
            try await app.test(
                .POST,
                path,
                beforeRequest: { request in
                    request.bearerAuth(bearer)
                    request.headers.replaceOrAdd(name: "If-Match", value: "\"\(UUID().uuidString.lowercased())\"")
                    request.headers.replaceOrAdd(name: "Idempotency-Key", value: UUID().uuidString)
                    request.headers.replaceOrAdd(name: "Content-Type", value: "application/octet-stream")
                    request.body.writeString("{}")
                }
            ) { response in
                #expect(response.status == .notFound)
            }
        }
    }
}


extension ParticipantTaskCompletionTests {
    private static func replayBody(for session: Components.Schemas.TaskSession, withWriterContext: Bool) throws -> Data {
        let bytes = try Fixture.response(for: session)
        guard withWriterContext else {
            return bytes
        }
        var response = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        var extensions = try #require(response["extension"] as? [[String: Any]])
        extensions.append(try TaskResponseAttributionTests.guideWriterContext())
        response["extension"] = extensions
        response["author"] = response["subject"]
        response["source"] = response["subject"]
        return try JSONSerialization.data(withJSONObject: response, options: [.sortedKeys])
    }

    private static func checkReplay(_ assignment: Fixture.Assignment, withWriterContext: Bool, on app: Application) async throws {
        let task = assignment.task
        let session = try await Fixture.start(task, on: app)
        #expect(UUID(uuidString: session.consentId) == assignment.consent)
        let bytes = try replayBody(for: session, withWriterContext: withWriterContext)
        let command = UUID()
        let early = try Fixture.response(for: session, authored: "2000-01-01T00:00:00Z")
        #expect(await Fixture.refuses(.unprocessableContent) {
            try await Fixture.complete(task.id, session: session, bytes: early, on: app, command: command)
        })
        let foreignSubject = try QuestionnaireResponseValidationTests.response()
        #expect(await Fixture.refuses(.unprocessableContent) {
            try await Fixture.complete(task.id, session: session, bytes: foreignSubject, on: app, command: command)
        })
        async let first = Fixture.complete(task.id, session: session, bytes: bytes, on: app, command: command)
        async let second = Fixture.complete(task.id, session: session, bytes: bytes, on: app, command: command)
        let (accepted, replayed) = try await (first, second)
        #expect(accepted == replayed)
        #expect(accepted.responseSHA256 == FHIRValidationClient.digest(bytes) && accepted.questionnaireSHA256 == task.sha256)
        #expect(accepted.revision == task.revision && UUID(uuidString: accepted.consentId) == assignment.consent)
        #expect(await Fixture.refuses(.conflict) { try await Fixture.complete(task.id, session: session, bytes: bytes, on: app) })
        #expect(await Fixture.refuses(.conflict) {
            try await Fixture.complete(task.id, session: session, bytes: bytes + Data([32]), on: app, command: command)
        })
        #expect(try await Fixture.complete(task.id, session: session, bytes: bytes, on: app, command: command) == accepted)
        #expect(try await Fixture.count("task_completions", on: app) == 1)
        let sql = try #require(app.db as? any SQLDatabase)
        let retained = try await sql.raw("SELECT id FROM stored_artifacts WHERE purpose = 'taskResponse' AND state = 'retained'").all()
        #expect(retained.count == 1)
    }

    private static func checkAuditRollback(_ assignment: Fixture.Assignment, on app: Application) async throws {
        let task = assignment.task
        let session = try await Fixture.start(task, on: app)
        let bytes = try Fixture.response(for: session)
        let before = try await Fixture.stored(task.id, on: app)
        try await Fixture.failAudit(.taskCompletionAccepted, on: app)
        await #expect(throws: (any Error).self) { try await Fixture.complete(task.id, session: session, bytes: bytes, on: app) }
        #expect(try await Fixture.count("task_completions", on: app) == 0)
        let sql = try #require(app.db as? any SQLDatabase)
        let retained = try await sql.raw("SELECT id FROM stored_artifacts WHERE purpose = 'taskResponse' AND state = 'retained'").all()
        #expect(retained.isEmpty)
        let after = try await Fixture.stored(task.id, on: app)
        #expect(after.version == before.version && after.projection == before.projection)
        let delta = try await app.grove[ConsentService.self].taskPage(
            enrollmentID: task.enrollmentId.requireId(), cursor: assignment.checkpoint, limit: 100
        )
        #expect(delta.items.isEmpty && delta.invalidated.isEmpty)
    }

    /// Two devices ask for different languages at once; one session wins and the other device receives a conflict.
    private static func raceLanguageSelection(_ task: TaskOccurrenceStore.Item, on app: Application) async throws -> Components.Schemas.TaskSession {
        let service = app.grove[ConsentService.self]
        let tag = "\"\(task.version)\""
        let english = try #require(LanguageTag(rawValue: "en-US"))
        let german = try #require(LanguageTag(rawValue: "de"))
        async let firstStart = Fixture.attempt { try await service.startTaskSession(task: task.id, tag: tag, language: english) }
        async let secondStart = Fixture.attempt { try await service.startTaskSession(task: task.id, tag: tag, language: german) }
        let sessions = await [firstStart, secondStart].compactMap { try? $0.get() }
        try #require(sessions.count == 1)
        #expect(try await Fixture.count("task_sessions", on: app) == 1)
        let again = try await service.startTaskSession(
            task: task.id, tag: tag, session: sessions[0].id.requireId(), language: sessions[0].language, startedAt: sessions[0].startedAt
        )
        #expect(again.id == sessions[0].id && again.consentId == sessions[0].consentId)
        return sessions[0]
    }

    /// Device B completes while device A's checked response is being stored, after both passed the first check.
    /// Device A's second transaction then finds B's completion and refuses.
    private static func raceCompletion(
        _ task: TaskOccurrenceStore.Item, session: Components.Schemas.TaskSession, storage: PublicationStorage, on app: Application
    ) async throws -> Components.Schemas.TaskCompletionReceipt {
        let deviceA = try Fixture.response(for: session, identifier: "device-a")
        let deviceB = try Fixture.response(for: session, identifier: "device-b")
        let winner = ReceiptBox()
        await storage.afterNextUpload {
            await winner.set(try await Fixture.complete(task.id, session: session, bytes: deviceB, on: app))
        }
        #expect(await Fixture.refuses(.conflict) { try await Fixture.complete(task.id, session: session, bytes: deviceA, on: app) })
        let receipt = try #require(await winner.receipt)
        #expect(receipt.responseSHA256 == FHIRValidationClient.digest(deviceB) && receipt.language == session.language)
        #expect(try await Fixture.count("task_completions", on: app) == 1)
        let sql = try #require(app.db as? any SQLDatabase)
        let retained = try await sql.raw("SELECT id FROM stored_artifacts WHERE purpose = 'taskResponse' AND state = 'retained'").all()
        #expect(retained.count == 1)
        return receipt
    }

    private static func checkCompletedStream(
        _ assignment: Fixture.Assignment,
        receipt: Components.Schemas.TaskCompletionReceipt,
        session: Components.Schemas.TaskSession,
        on app: Application
    ) async throws {
        let task = assignment.task
        let service = app.grove[ConsentService.self]
        let delta = try await service.taskPage(enrollmentID: task.enrollmentId.requireId(), cursor: assignment.checkpoint, limit: 100)
        let completed = try #require(delta.items.first { $0.id == task.id })
        #expect(completed.state == .completed && completed.resultReferences == [receipt.id] && completed.version > task.version)
        #expect(completed.sha256 == task.sha256 && completed.dueAt == task.dueAt && !delta.invalidated.contains(task.id))
        let snapshot = try await service.taskPage(enrollmentID: task.enrollmentId.requireId(), cursor: nil, limit: 100)
        #expect(snapshot.items.first { $0.id == task.id } == completed)
        #expect(await Fixture.refuses(.conflict) {
            try await service.startTaskSession(task: task.id, tag: "\"\(completed.version)\"", language: session.language)
        })
    }

    private static func checkRevisionAdoption(_ assignment: Fixture.Assignment, offline: Bool, on app: Application) async throws {
        let task = assignment.task
        let enrollment = try task.enrollmentId.requireId()
        let service = app.grove[ConsentService.self]
        let language = try #require(LanguageTag(rawValue: "en-US"))
        let id = UUID()
        let startedAt = try TaskOccurrenceStore.microseconds(TaskClock.now())
        let cutoff = try #require(task.cutoffAt)
        @Sendable
        func confirm(id: UUID, at start: Date) async throws -> Components.Schemas.TaskSession {
            try await service.startTaskSession(task: task.id, tag: "\"\(task.version)\"", session: id, language: language, startedAt: start)
        }
        let confirmed = offline ? nil : try await confirm(id: id, at: startedAt)
        let nextRevision = task.revision + 1
        let adoption = try await ClinicalEventStoreTests.acceptConsent(enrollmentID: enrollment, on: app, revision: nextRevision)
        let adoptedAt = try #require(adoption.createdAt)
        let calendar = try PublishedTaskPlan.calendar(timeZone: task.timeZone)
        try #require(task.opensAt <= startedAt && startedAt < adoptedAt && adoptedAt < task.dueAt && task.dueAt < cutoff)
        #expect(calendar.isDate(adoptedAt, inSameDayAs: task.dueAt))

        let delta = try await service.taskPage(enrollmentID: enrollment, cursor: assignment.checkpoint, limit: 100)
        #expect(delta.invalidated.contains(task.id) && !delta.items.contains { $0.id == task.id })
        // The server repeats the work under the new revision only while it does not know of the session.
        let repeated = delta.items.filter { $0.scheduleId == task.scheduleId && $0.dueAt == task.dueAt }
        #expect(repeated.map(\.revision) == (offline ? [nextRevision] : []))
        if offline {
            let obsolete = await Fixture.attempt { try await confirm(id: UUID(), at: adoptedAt) }
            if case .failure(let error) = obsolete {
                #expect((error as? ServerError)?.status == .conflict)
                #expect((error as? ServerError)?.detail == "The adopted task revision changed")
            } else {
                Issue.record("A first session was confirmed under the obsolete revision")
            }
            let enrollmentRow = try #require(try await Enrollment.find(enrollment, on: app.db))
            let end = try #require(enrollmentRow.endsAt)
            #expect(try await Fixture.count("task_sessions", on: app) == 0)
            let confirmedAtEnd = try await TaskClock.$source.withValue({ end }) { try await confirm(id: id, at: startedAt) }
            #expect(UUID(uuidString: confirmedAtEnd.consentId) == assignment.consent)
        }
        let sessionA = try await confirm(id: id, at: startedAt)
        if let confirmed { #expect(sessionA == confirmed) }
        #expect(UUID(uuidString: sessionA.consentId) == assignment.consent)
        let competing = await Fixture.attempt { try await confirm(id: UUID(), at: startedAt) }
        if case .failure(let error) = competing {
            #expect((error as? ServerError)?.title == "Task Session Superseded")
        } else {
            Issue.record("A competing session was confirmed")
        }
        let checkpoint = try #require(delta.checkpoint.flatMap(UUID.init(uuidString:)))
        try await Self.checkLateRevisionCompletion(
            assignment, session: sessionA, cutoff: cutoff, afterAdoption: (checkpoint, repeated.map(\.id)), on: app
        )
    }

    private static func checkLateRevisionCompletion(
        _ assignment: Fixture.Assignment,
        session: Components.Schemas.TaskSession,
        cutoff: Date,
        afterAdoption: (checkpoint: UUID, repeated: [String]),
        on app: Application
    ) async throws {
        let task = assignment.task
        // An export captured while the occurrence is removed keeps it cancelled after the late completion.
        let exporter = try await FrozenTaskExportTests.exporter()
        let earlier = try await FrozenTaskExportTests.create(assignment.study, app: app, bearer: exporter)
        let authored = StudyPointExport.timestamp(task.dueAt)
        let bytes = try Fixture.response(for: session, authored: authored)
        let command = UUID()
        let receipt = try await TaskClock.$source.withValue({ cutoff.addingTimeInterval(60) }) {
            let receipt = try await Fixture.complete(task.id, session: session, bytes: bytes, on: app, command: command)
            #expect(try await Fixture.complete(task.id, session: session, bytes: bytes, on: app, command: command) == receipt)
            return receipt
        }
        #expect(UUID(uuidString: receipt.consentId) == assignment.consent && receipt.revision == task.revision)
        #expect(receipt.questionnaireSHA256 == task.sha256 && receipt.performanceWindow == session.performanceWindow && receipt.authored == authored)
        #expect(try await Fixture.count("task_completions", on: app) == 1)
        let service = app.grove[ConsentService.self]
        let enrollment = try task.enrollmentId.requireId()
        let caughtUp = try await Fixture.drain(service, enrollment: enrollment, from: assignment.checkpoint)
        let outcome = try #require(caughtUp.items.first { $0.id == task.id })
        #expect(outcome.state == .completed && outcome.resultReferences == [receipt.id])
        #expect(!caughtUp.invalidated.contains(task.id))
        let afterRemoval = try await service.taskPage(enrollmentID: enrollment, cursor: afterAdoption.checkpoint, limit: 100)
        #expect(afterRemoval.items == [outcome] && afterRemoval.invalidated == afterAdoption.repeated)
        let sql = try #require(app.db as? any SQLDatabase)
        let row = try #require(try await sql.raw("SELECT invalidated_version, invalidated_at FROM task_occurrences WHERE id = \(bind: task.id)").first())
        let removal = try row.decode(column: "invalidated_version", as: Int64.self)
        #expect(task.version < removal && removal < outcome.version)
        #expect(try row.decode(column: "invalidated_at", as: Date?.self) != nil)
        let frozen = try await FrozenTaskExportTests.execute(earlier, app: app, bearer: exporter)
        #expect(frozen.members.first { $0.bundleId == task.id }?.taskStatus == .cancelled)
        // The removed occurrence still exports with the outcome of its earlier session.
        let path = try await FrozenTaskExportTests.create(assignment.study, app: app, bearer: exporter)
        let export = try await FrozenTaskExportTests.execute(path, app: app, bearer: exporter)
        #expect(export.members.first { $0.bundleId == task.id }?.taskStatus == .completed)
    }

    private static func checkOwnedHTTPCompletion(_ assignment: Fixture.Assignment, finite: Bool, on app: Application) async throws {
        let owner = try await Fixture.token()
        let session = try await Fixture.startHTTPSession(assignment.task, owner: owner, language: finite ? "de" : "en-US", on: app)
        let bytes = try Fixture.response(for: session)
        let command = UUID()
        func complete(_ bearer: String) async throws -> TestingHTTPResponse {
            try await Fixture.completeHTTP(assignment.task.id, session: session, bytes: bytes, bearer: bearer, command: command, on: app)
        }
        let accepted = try await complete(owner)
        try #require(accepted.status == .ok)
        #expect(accepted.headers.first(name: .cacheControl) == "no-store")
        let receipt = try Fixture.decode(Components.Schemas.TaskCompletionReceipt.self, from: accepted)
        #expect(receipt.taskId == assignment.task.id && receipt.language == session.language)
        #expect(receipt.subjectIdentifier.value == assignment.task.enrollmentId)
        #expect(receipt.consentId == session.consentId && receipt.performanceWindow == session.performanceWindow)
        #expect((receipt.performanceWindow.end != nil) == finite)
        try await adoptNextRevisionKeepingTheOutcome(assignment, receipt: receipt, on: app)
        let replay = try await complete(owner)
        try #require(replay.status == .ok)
        #expect(try Fixture.decode(Components.Schemas.TaskCompletionReceipt.self, from: replay) == receipt)
        #expect(try await Fixture.count("task_completions", on: app) == 1)
        let foreign = try await complete(try await Fixture.token(subject: "foreign-participant"))
        #expect(foreign.status == .notFound)
        #expect(!foreign.body.string.contains(receipt.id))
    }

    private static func adoptNextRevisionKeepingTheOutcome(
        _ assignment: Fixture.Assignment, receipt: Components.Schemas.TaskCompletionReceipt, on app: Application
    ) async throws {
        let replacement = try await PublishedStudyFixtures.createPublishedStudy(
            on: app.db, studyId: assignment.study, revision: assignment.task.revision + 1
        )
        try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
            let enrollment = try assignment.task.enrollmentId.requireId()
            _ = try await ClinicalEventStoreTests.acceptConsent(enrollmentID: enrollment, on: app, revision: replacement.revision)
            let snapshot = try await app.grove[ConsentService.self].taskPage(enrollmentID: enrollment, cursor: nil, limit: 100)
            let kept = try #require(snapshot.items.first { $0.id == assignment.task.id })
            #expect(kept.state == .completed && kept.resultReferences == [receipt.id])
        }
    }
}
