// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit
import Testing
import TroveAPIServer
import TroveAPITypes
@testable import TroveServer
import VaporTesting


/// Task store exports of occurrences assigned, completed, failed, excused and stopped through the participant and study APIs.
struct FrozenTaskExportTests {
    private typealias Fixture = TaskCompletionFixture

    struct Export {
        let manifest: Components.Schemas.FrozenExport
        let members: [Components.Schemas.FrozenExportMember]
        let data: Data
        let path: String
    }

    private static let groups = ["/Test Group/researcher", "/Test Group/data-reader", "/Test Group/principal-investigator"]

    static func exporter() async throws -> String {
        try await Fixture.token(subject: "researcher-test-user", roles: [], groups: groups)
    }

    static func create(_ study: UUID, app: Application, bearer: String, request: UUID = UUID()) async throws -> String {
        let created = try await FrozenStudyExportTests.create(study: study, request: request, app: app, bearer: bearer)
        try #require(created.status == .ok)
        return "\(apiBasePath)/studies/\(study)/exports/\(try FrozenStudyExportTests.manifest(created).id)"
    }

    /// Executes a captured export and returns its manifest, index and downloaded bytes.
    static func execute(_ path: String, app: Application, bearer: String) async throws -> Export {
        let executed = try await app.sendRequest(.POST, path + "/execution?background=false") { $0.bearerAuth(bearer) }
        try #require(executed.status == .ok)
        let members = try await index(path, app: app, bearer: bearer)
        let download = try await app.sendRequest(.GET, path + "/download") { $0.bearerAuth(bearer) }
        try #require(download.status == .ok)
        let data = Data(download.body.readableBytesView)
        return .init(manifest: try FrozenStudyExportTests.manifest(executed), members: members, data: data, path: path)
    }

    private static func submit(
        _ task: TaskOccurrenceStore.Item, identifier: String, owner: String, on app: Application
    ) async throws -> Components.Schemas.TaskCompletionReceipt {
        let session = try await Fixture.startHTTPSession(task, owner: owner, language: "de", on: app)
        let bytes = try Fixture.response(for: session, identifier: identifier)
        let result = try await Fixture.completeHTTP(task.id, session: session, bytes: bytes, bearer: owner, command: UUID(), on: app)
        try #require(result.status == .ok)
        return try Fixture.decode(Components.Schemas.TaskCompletionReceipt.self, from: result)
    }

    private static func tasks(_ assignment: Fixture.Assignment, on app: Application) async throws -> [TaskOccurrenceStore.Item] {
        try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
            try await app.grove[ConsentService.self].taskPage(enrollmentID: assignment.task.enrollmentId.requireId(), cursor: nil, limit: 100)
        }
        .items.sorted { $0.dueAt < $1.dueAt }
    }

    private static func status(_ lines: [FrozenStudyExportTests.Line], _ id: String) throws -> String? {
        try FrozenStudyExportTests.task(lines, id: id).resources.first?["status"]?.string
    }

    private static func checkDenied(_ path: String, study: UUID, request: UUID, app: Application, bearer: String) async throws {
        for suffix in ["", "/records", "/download"] {
            try await app.test(.GET, path + suffix, beforeRequest: { $0.bearerAuth(bearer) }) { #expect($0.status == .forbidden) }
        }
        try await app.test(.POST, path + "/execution?background=false", beforeRequest: { $0.bearerAuth(bearer) }) { #expect($0.status == .forbidden) }
        let denied = try await FrozenStudyExportTests.create(study: study, request: request, app: app, bearer: bearer)
        #expect(denied.status == .forbidden)
    }

    private static func checkCompleted(
        _ export: Export, assignment: Fixture.Assignment, receipt: Components.Schemas.TaskCompletionReceipt, finite: Bool, on app: Application
    ) async throws {
        let version = try await Self.completionVersion(receipt, on: app)
        try await Self.checkImmutableAssignment(assignment.task, outcomeVersion: version, on: app)
        let completed = export.members.filter { $0.taskStatus == .completed }
        #expect(completed.map(\.versions) == [["QuestionnaireResponse/\(receipt.id.lowercased())/_history/\(version)"]])
        let lines = try FrozenStudyExportTests.lines(export.data)
        let line = try FrozenStudyExportTests.task(lines, id: assignment.task.id)
        let task = try #require(line.resources.first)
        let base = "https://studies.trove.test/fhir/studies/" + assignment.study.uuidString.lowercased()
        let activity = base + "/ActivityDefinition/" + assignment.task.componentId + "|" + String(assignment.task.revision)
        #expect(task["instantiatesCanonical"]?.string == activity)
        let plan = base + "/PlanDefinition/" + assignment.study.uuidString.lowercased() + "|" + String(assignment.task.revision)
        #expect(task["input"]?.array?.contains { $0["valueCanonical"]?.string == plan } == true)
        #expect((task["input"]?.array?.first?["valuePeriod"]?["end"] != nil) == finite)
        #expect(line.resources.last?["language"]?.string == "de" && line.resources.last?["partOf"] == nil)
        try FrozenStudyExportTests.checkPublishedQuestionnaire(in: export.data, assignment: assignment.task, task: task)
    }

    private static func excuseAfterWindow(_ task: TaskOccurrenceStore.Item, study: UUID, bearer: String, on app: Application) async throws {
        let windowEnd = try #require(task.cutoffAt)
        let excused = try await app.sendRequest(.POST, "\(apiBasePath)/studies/\(study)/tasks/\(task.id)/excusal") { request in
            request.bearerAuth(bearer)
            request.headers.replaceOrAdd(name: "If-Match", value: "\"\(task.version)\"")
        }
        try #require(excused.status == .ok)
        let sql = try #require(app.db as? any SQLDatabase)
        try await sql.raw("UPDATE task_excusals SET excused_at = \(bind: windowEnd.addingTimeInterval(3600)) WHERE task_id = \(bind: task.id)").run()
    }

    private static func checkExcusals(_ export: Export, lines: [FrozenStudyExportTests.Line], excused: String, lapsed: String) throws {
        let excusal = try #require(try FrozenStudyExportTests.task(lines, id: excused).resources.first)
        #expect(excusal["status"]?.string == "cancelled" && excusal["statusReason"]?["coding"]?.array?.first?["code"]?.string == "excused")
        #expect(export.members.first { $0.bundleId == excused }?.taskStatusReason == .excused)
        let missed = try #require(try FrozenStudyExportTests.task(lines, id: lapsed).resources.first)
        #expect(missed["status"]?.string == "ready" && missed["statusReason"] == nil)
        #expect(missed["lastModified"]?.string == missed["authoredOn"]?.string)
    }

    /// Participant admissions, a frozen export, a later admission, replay and withdrawal.
    @Test(arguments: [false, true])
    func laterAdmissionsLeaveTheSnapshotUnchanged(finite: Bool) async throws {
        try await PublicationWorkflowFixtures.withApp(validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let assignment = try await Fixture.assign(app: app, researcher: researcher, finite: finite)
            let owner = try await Fixture.token()
            let exporter = try await Self.exporter()
            let first = try await Self.submit(assignment.task, identifier: "first", owner: owner, on: app)
            let open = try #require(try await Self.tasks(assignment, on: app).first { $0.state == .assigned })
            let request = UUID()
            let path = try await Self.create(assignment.study, app: app, bearer: exporter, request: request)
            _ = try await Self.submit(open, identifier: "second", owner: owner, on: app)
            let export = try await Self.execute(path, app: app, bearer: exporter)
            try FrozenStudyExportTests.retain(export.data, name: finite ? "http-finite" : "http-open")
            #expect(export.manifest.sha256 == FHIRValidationClient.digest(export.data))
            #expect(export.members.first?.kind == .definitions && export.members.count == export.manifest.recordCount)
            #expect(export.members.first { $0.bundleId == open.id }?.taskStatus == .ready)
            try await Self.checkCompleted(export, assignment: assignment, receipt: first, finite: finite, on: app)
            let again = try await app.sendRequest(.GET, path + "/download") { $0.bearerAuth(exporter) }
            #expect(Data(again.body.readableBytesView) == export.data)
            let replay = try await Self.execute(try await Self.create(assignment.study, app: app, bearer: exporter), app: app, bearer: exporter)
            let (lines, replayed) = (try FrozenStudyExportTests.lines(export.data), try FrozenStudyExportTests.lines(replay.data))
            let enrollment = try Self.checkTaskEnrollment(export.data, study: assignment.study, id: assignment.task.enrollmentId)
            #expect(try Self.checkTaskEnrollment(replay.data, study: assignment.study, id: assignment.task.enrollmentId) == enrollment)
            let original = try FrozenStudyExportTests.task(lines, id: assignment.task.id).bytes
            #expect(try FrozenStudyExportTests.task(replayed, id: assignment.task.id).bytes == original)
            #expect(try Self.status(replayed, open.id) == "completed")
            _ = try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                try await app.grove[ParticipantEnrollmentService.self].withdraw(enrollmentId: assignment.task.enrollmentId.requireId())
            }
            try await Self.checkDenied(path, study: assignment.study, request: request, app: app, bearer: exporter)
        }
    }

    @Test
    func excusedAndReplacedOccurrencesAreCancelled() async throws {
        try await PublicationWorkflowFixtures.withApp(validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            try await ProtectTaskHistory().revert(on: app.db) // Deliberately altered test evidence.
            let assignment = try await Fixture.assign(app: app, researcher: researcher, finite: true)
            let exporter = try await Self.exporter()
            let open = try await Self.tasks(assignment, on: app)
            let excusable = try #require(open.last)
            let lapsed = try #require(open.dropLast().last)
            try await Self.excuseAfterWindow(lapsed, study: assignment.study, bearer: exporter, on: app)
            let excused = try await app.sendRequest(.POST, "\(apiBasePath)/studies/\(assignment.study)/tasks/\(excusable.id)/excusal") { request in
                request.bearerAuth(exporter)
                request.headers.replaceOrAdd(name: "If-Match", value: "\"\(excusable.version)\"")
            }
            try #require(excused.status == .ok)
            try await Fixture.publish(studyID: assignment.study, app: app, researcher: researcher)
            _ = try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                try await ClinicalEventStoreTests.acceptConsent(enrollmentID: assignment.task.enrollmentId.requireId(), on: app, revision: 2)
            }
            let export = try await Self.execute(try await Self.create(assignment.study, app: app, bearer: exporter), app: app, bearer: exporter)
            try FrozenStudyExportTests.retain(export.data, name: "http-cancelled")
            let lines = try FrozenStudyExportTests.lines(export.data)
            #expect(export.members.filter { $0.kind == .definitions }.map(\.publicationRevisions) == [[1], [2]])
            _ = try Self.checkTaskEnrollment(export.data, study: assignment.study, id: assignment.task.enrollmentId)
            try Self.checkExcusals(export, lines: lines, excused: excusable.id, lapsed: lapsed.id)
            let sql = try #require(app.db as? any SQLDatabase)
            let replaced = export.members.filter {
                $0.taskStatus == .cancelled && $0.taskStatusReason == nil && $0.publicationRevisions == [1] && $0.bundleId != lapsed.id
            }
            #expect(!replaced.isEmpty)
            for member in replaced {
                let task = try #require(try FrozenStudyExportTests.task(lines, id: member.bundleId).resources.first)
                let row = try #require(try await sql.raw("SELECT invalidated_at FROM task_occurrences WHERE id = \(bind: member.bundleId)").first())
                let removedAt = try TroveDateTranscoder().encode(try row.decode(column: "invalidated_at", as: Date.self))
                #expect(task["lastModified"]?.string == removedAt && task["statusReason"] == nil)
            }
            #expect(export.members.contains { $0.taskStatus == .ready && $0.publicationRevisions == [2] })
        }
    }

    /// A failed occurrence is exported as failed at its failure time, without a result.
    @Test
    func failedOccurrenceIsExportedAsFailed() async throws {
        try await PublicationWorkflowFixtures.withApp(validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let assignment = try await Fixture.assign(app: app, researcher: researcher)
            let owner = try await Fixture.token()
            let session = try await Fixture.startHTTPSession(assignment.task, owner: owner, language: "en-US", on: app)
            let receipt = try await Self.fail(assignment.task, session: session, owner: owner, on: app)
            try await Self.checkImmutableAssignment(assignment.task, outcomeVersion: receipt.version, on: app)
            let exporter = try await Self.exporter()
            let export = try await Self.execute(try await Self.create(assignment.study, app: app, bearer: exporter), app: app, bearer: exporter)
            try FrozenStudyExportTests.retain(export.data, name: "http-failed")
            let lines = try FrozenStudyExportTests.lines(export.data)
            let line = try FrozenStudyExportTests.task(lines, id: assignment.task.id)
            let task = try #require(line.resources.first)
            #expect(line.resources.count == 1 && task["status"]?.string == "failed" && task["output"] == nil && task["statusReason"] == nil)
            #expect(task["lastModified"]?.string == (try TroveDateTranscoder().encode(receipt.failedAt)))
            let member = try #require(export.members.first { $0.bundleId == assignment.task.id })
            #expect(member.taskStatus == .failed && member.taskStatusReason == nil)
        }
    }

    /// An excusal stamped before the assignment by a skewed replica clock still exports; lastModified then states authoredOn,
    /// and authoredOn is the stored assignment time.
    @Test
    func outcomeTimeBeforeTheAssignmentExportsAtTheAssignmentTime() async throws {
        try await PublicationWorkflowFixtures.withApp(validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            try await ProtectTaskHistory().revert(on: app.db) // Deliberately altered test evidence.
            let assignment = try await Fixture.assign(app: app, researcher: researcher)
            let task = assignment.task
            let exporter = try await Self.exporter()
            let excused = try await app.sendRequest(.POST, "\(apiBasePath)/studies/\(assignment.study)/tasks/\(task.id)/excusal") { request in
                request.bearerAuth(exporter)
                request.headers.replaceOrAdd(name: "If-Match", value: "\"\(task.version)\"")
            }
            try #require(excused.status == .ok)
            let sql = try #require(app.db as? any SQLDatabase)
            let row = try #require(try await sql.raw("SELECT assigned_at FROM task_occurrences WHERE id = \(bind: task.id)").first())
            let assignedAt = try row.decode(column: "assigned_at", as: Date.self)
            try await sql.raw("UPDATE task_excusals SET excused_at = \(bind: assignedAt.addingTimeInterval(-10)) WHERE task_id = \(bind: task.id)").run()
            let export = try await Self.execute(try await Self.create(assignment.study, app: app, bearer: exporter), app: app, bearer: exporter)
            let resource = try #require(try FrozenStudyExportTests.task(FrozenStudyExportTests.lines(export.data), id: task.id).resources.first)
            let authoredOn = try TroveDateTranscoder().encode(assignedAt)
            #expect(resource["status"]?.string == "cancelled" && resource["statusReason"] != nil)
            #expect(resource["authoredOn"]?.string == authoredOn && resource["lastModified"]?.string == authoredOn)
        }
    }

    @Test
    func revokedExportGrantsDenyEveryRead() async throws {
        try await PublicationWorkflowFixtures.withApp(validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let assignment = try await Fixture.assign(app: app, researcher: researcher)
            let exporter = try await Self.exporter()
            let path = try await Self.create(assignment.study, app: app, bearer: exporter)
            _ = try await Self.execute(path, app: app, bearer: exporter)
            let sql = try #require(app.db as? any SQLDatabase)
            let disclosures = try await sql.raw("SELECT id FROM audit_events WHERE action = 'study.export.disclosure'").all().count
            // The same token loses access when its export grants are revoked, whatever else it keeps.
            let remaining = [
                ["/Test Group/researcher", "/Test Group/data-reader"], ["/Test Group/researcher", "/Test Group/audit-reader"], ["/Test Group/admin"]
            ]
            for groups in remaining {
                try await TeamFixtures.synchronize(subject: TeamFixtures.researcherSubject, paths: groups, on: app.db)
                try await Self.checkDenied(path, study: assignment.study, request: UUID(), app: app, bearer: exporter)
            }
            #expect(try await sql.raw("SELECT id FROM audit_events WHERE action = 'study.export.disclosure'").all().count == disclosures)
        }
    }

    @Test
    func changedAcceptedResultDeniesTheExport() async throws {
        try await PublicationWorkflowFixtures.withApp(validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            try await ProtectTaskHistory().revert(on: app.db) // Deliberately altered test evidence.
            let assignment = try await Fixture.assign(app: app, researcher: researcher)
            let exporter = try await Self.exporter()
            _ = try await Self.submit(assignment.task, identifier: "first", owner: try await Fixture.token(), on: app)
            let path = try await Self.create(assignment.study, app: app, bearer: exporter)
            let sql = try #require(app.db as? any SQLDatabase)
            let row = try #require(try await sql.raw("SELECT receipt FROM task_completions").first())
            let receipt = try row.decode(column: "receipt", as: String.self)
            let changed = receipt.replacingOccurrences(of: "\"language\":\"de\"", with: "\"language\":\"en-US\"")
            try #require(changed != receipt)
            try await sql.raw("UPDATE task_completions SET receipt = \(bind: changed)").run()
            try await app.test(.POST, path + "/execution", beforeRequest: { $0.bearerAuth(exporter) }) { #expect($0.status == .forbidden) }
            let denied = try await FrozenStudyExportTests.create(study: assignment.study, request: UUID(), app: app, bearer: exporter)
            #expect(denied.status == .forbidden)
            #expect(try await sql.raw("SELECT id FROM study_export_files").all().isEmpty)
        }
    }
}


extension FrozenTaskExportTests {
    enum InvalidOpeningTime: Sendable, CaseIterable {
        case missing, null, number, invalidText, invalidDate, noncanonical

        var value: Any? {
            switch self {
            case .missing: nil
            case .null: NSNull()
            case .number: 1
            case .invalidText: "unknown"
            case .invalidDate: "2099-02-29T00:00:00.000000Z"
            case .noncanonical: "2099-01-01T00:00:00+00:00"
            }
        }
    }

    /// The researcher of the test token, or another identity that holds only the grants assigned to it.
    static func exportActor(subject: String = TeamFixtures.researcherSubject) -> AuthContext {
        AuthContext(
            issuer: TestApp.researcherIssuer,
            subject: subject,
            email: "investigator@example.org",
            roles: [],
            realm: .researcher,
            participantRole: TestApp.participantRole
        )
    }

    /// Supplies the task clock directly because the HTTP test transport creates a new request task.
    static func capture(
        _ study: UUID, at time: Date, app: Application, request: UUID = UUID(), scope: Components.Schemas.FrozenExportScope? = nil
    ) async throws -> String {
        let manifest = try await TaskClock.$now.withValue({ time }) {
            try await AuthContext.$current.withValue(exportActor()) {
                try await app.grove[StudyService.self].createStudyExport(
                    studyID: study, input: .init(requestId: request.uuidString, versions: .current, scope: scope)
                )
            }
        }
        return "\(apiBasePath)/studies/\(study)/exports/\(manifest.id)"
    }

    @Test
    func captureDatesOutcomesAcceptedDuringArchivePrefetch() async throws {
        let storage = RecordingDownloadStorage()
        try await PublicationWorkflowFixtures.withApp(storageProvider: storage, validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let assignment = try await Fixture.assign(app: app, researcher: researcher)
            let owner = try await Fixture.token()
            let exporter = try await Self.exporter()
            await storage.reset {
                _ = try await Self.submit(assignment.task, identifier: "during-prefetch", owner: owner, on: app)
            }
            let path = try await Self.create(assignment.study, app: app, bearer: exporter)
            let export = try await Self.execute(path, app: app, bearer: exporter)
            let line = try FrozenStudyExportTests.task(FrozenStudyExportTests.lines(export.data), id: assignment.task.id)
            let task = try #require(line.resources.first)
            #expect(task["status"]?.string == "completed")
            let modified = try TroveDateTranscoder().decode(#require(task["lastModified"]?.string))
            #expect(modified <= export.manifest.capturedAt)
        }
    }

    @Test
    func newlyEligibleArchiveDuringPrefetchRequiresRetry() async throws {
        let storage = RecordingDownloadStorage()
        try await PublicationWorkflowFixtures.withApp(storageProvider: storage, validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let assignment = try await Fixture.assign(app: app, researcher: researcher)
            let exporter = try await Self.exporter()
            let request = UUID()
            await storage.reset {
                try await Fixture.publish(studyID: assignment.study, app: app, researcher: researcher)
                _ = try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                    try await ClinicalEventStoreTests.acceptConsent(enrollmentID: assignment.task.enrollmentId.requireId(), on: app, revision: 2)
                }
            }
            let first = try await FrozenStudyExportTests.create(study: assignment.study, request: request, app: app, bearer: exporter)
            #expect(first.status == .conflict)
            let sql = try #require(app.db as? any SQLDatabase)
            let stored = try await sql.raw("SELECT id FROM study_export_jobs WHERE request_id = \(bind: request)").first()
            #expect(stored == nil)
            let path = try await Self.create(assignment.study, app: app, bearer: exporter, request: request)
            let export = try await Self.execute(path, app: app, bearer: exporter)
            #expect(export.members.filter { $0.kind == .definitions }.map(\.publicationRevisions) == [[1], [2]])
        }
    }

    @Test
    func captureOnlyIncludesOccurrencesWhoseWindowsHaveOpened() async throws {
        try await PublicationWorkflowFixtures.withApp(validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let assignment = try await Fixture.assign(app: app, researcher: researcher, finite: true, includeFuture: true)
            let exporter = try await Self.exporter()
            let occurrences = try await Self.tasks(assignment, on: app)
            let path = try await Self.create(assignment.study, app: app, bearer: exporter)
            let export = try await Self.execute(path, app: app, bearer: exporter)
            let selected = occurrences.filter { $0.opensAt <= export.manifest.capturedAt }.map(\.id)
            try #require(selected.contains(assignment.task.id) && selected.count < occurrences.count)
            #expect(Set(export.members.filter { $0.kind == .task }.map(\.bundleId)) == Set(selected))
            let boundary = assignment.task.opensAt
            try await app.db.transaction { database in
                let atOpening = try await TaskExportMember.select(study: assignment.study, ids: nil, on: database, openedBy: boundary)
                let beforeOpening = try await TaskExportMember.select(
                    study: assignment.study, ids: nil, on: database, openedBy: boundary.addingTimeInterval(-0.000_001)
                )
                #expect(atOpening.contains { $0.occurrence == assignment.task.id })
                #expect(!beforeOpening.contains { $0.occurrence == assignment.task.id })
            }
        }
    }

    @Test(arguments: InvalidOpeningTime.allCases)
    func captureRejectsAnOccurrenceWithAnInvalidOpeningTime(opening: InvalidOpeningTime) async throws {
        try await PublicationWorkflowFixtures.withApp(validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let assignment = try await Fixture.assign(app: app, researcher: researcher)
            let exporter = try await Self.exporter()
            let request = UUID()
            let sql = try #require(app.db as? any SQLDatabase)
            try await Self.insertMalformedOpening(opening, alongside: assignment.task, on: sql)
            let response = try await FrozenStudyExportTests.create(study: assignment.study, request: request, app: app, bearer: exporter)
            #expect(response.status == .internalServerError)
            #expect(try await sql.raw("SELECT id FROM study_export_jobs WHERE request_id = \(bind: request)").all().isEmpty)
        }
    }

    @Test
    func replayDoesNotAddOccurrencesThatOpenedAfterCapture() async throws {
        try await PublicationWorkflowFixtures.withApp(validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let assignment = try await Fixture.assign(app: app, researcher: researcher, finite: true, includeFuture: true)
            let exporter = try await Self.exporter()
            let before = assignment.task.opensAt
            let occurrences = try await Self.tasks(assignment, on: app)
            let future = try #require(occurrences.first { $0.opensAt > before })
            let request = UUID()
            let path = try await Self.capture(assignment.study, at: before, app: app, request: request)
            let captured = try await Self.execute(path, app: app, bearer: exporter)
            #expect(!captured.members.contains { $0.bundleId == future.id })
            let retryPath = try await Self.capture(assignment.study, at: future.opensAt, app: app, request: request)
            let retry = try await Self.execute(retryPath, app: app, bearer: exporter)
            #expect(retryPath == path)
            #expect(retry.manifest.capturedAt == captured.manifest.capturedAt)
            #expect(retry.data == captured.data)
            let freshPath = try await Self.capture(assignment.study, at: future.opensAt, app: app)
            let fresh = try await Self.execute(freshPath, app: app, bearer: exporter)
            #expect(fresh.members.contains { $0.bundleId == future.id })
        }
    }
}


extension FrozenTaskExportTests {
    @Test
    func recoveryReturnsAndAuditsOnlyTheExactPublishedAttempt() async throws {
        try await PublicationWorkflowFixtures.withApp(validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let assignment = try await Fixture.assign(app: app, researcher: researcher)
            let exporter = try await Self.exporter()
            let path = try await Self.create(assignment.study, app: app, bearer: exporter)
            let published = try await Self.execute(path, app: app, bearer: exporter).manifest
            let job = try published.id.requireId()
            let sql = try #require(app.db as? any SQLDatabase)
            let file = try #require(try await sql.raw("SELECT attempt_id FROM study_export_files WHERE id = \(bind: job)").first())
            let attempt = try file.decode(column: "attempt_id", as: UUID.self)
            let service = app.grove[StudyService.self]
            let audit = sql.raw("""
                SELECT id FROM audit_events WHERE action = 'study.export.disclosure' AND target_id = \(bind: job)
                    AND target_version = 'manifest' AND outcome = 'disclosure_intent'
                """)
            let before = try await audit.all().count
            let manifest = try await AuthContext.$current.withValue(Self.exportActor()) {
                let stale = try await service.recoverStudyExport(studyID: assignment.study, lease: .init(jobID: job, attemptID: UUID()))
                #expect(stale == nil)
                return try await service.recoverStudyExport(studyID: assignment.study, lease: .init(jobID: job, attemptID: attempt))
            }
            #expect(manifest?.id == published.id)
            #expect(manifest?.status == .ready)
            #expect(manifest?.sha256 == published.sha256)
            #expect(try await audit.all().count == before + 1)

            try await TeamFixtures.assign(["/Test Group/researcher"], to: "member-without-grants")
            await #expect(throws: (any Error).self) {
                try await AuthContext.$current.withValue(Self.exportActor(subject: "member-without-grants")) {
                    _ = try await service.recoverStudyExport(studyID: assignment.study, lease: .init(jobID: job, attemptID: attempt))
                }
            }
            #expect(try await audit.all().count == before + 1)
        }
    }

    @Test
    func aReplacementExecutionPublishesWhileTheOriginalStillRenders() async throws {
        let storage = RecordingDownloadStorage()
        try await PublicationWorkflowFixtures.withApp(storageProvider: storage, validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let assignment = try await Fixture.assign(app: app, researcher: researcher)
            let exporter = try await Self.exporter()
            let path = try await Self.create(assignment.study, app: app, bearer: exporter)
            let id = try #require(UUID(uuidString: path.split(separator: "/").last.map(String.init) ?? ""))
            await storage.reset {
                let sql = try #require(app.db as? any SQLDatabase)
                let expired: SQLQueryString = sql.dialect.name == "sqlite"
                    ? "\(StudyExportExecution.sqliteClock) - 1.0"
                    : "clock_timestamp() - interval '1 second'"
                try await sql.raw("""
                    UPDATE study_export_executions SET lease_expires_at = \(expired) WHERE id = \(bind: id)
                    """)
                    .run()
                let replacement = try await app.sendRequest(.POST, path + "/execution?background=false") { $0.bearerAuth(exporter) }
                try #require(replacement.status == .ok)
                #expect(try FrozenStudyExportTests.manifest(replacement).status == .ready)
            }
            let displaced = try await app.sendRequest(.POST, path + "/execution?background=false") { $0.bearerAuth(exporter) }
            #expect(displaced.status == .conflict)
            let retried = try await Self.execute(path, app: app, bearer: exporter)
            #expect(retried.manifest.status == .ready)
            let sql = try #require(app.db as? any SQLDatabase)
            #expect(try await sql.raw("SELECT id FROM study_export_files WHERE id = \(bind: id)").all().count == 1)
        }
    }
}
