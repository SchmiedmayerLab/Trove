// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import FluentPostgresDriver
import Foundation
import GroveStudyDefinition
import HTTPTypes
import JWTKit
import OpenAPIRuntime
import SQLKit
import Testing
import TroveAPIServer
import TroveAPITypes
import VaporTesting


@testable import TroveServer


/// A participant's study with published Questionnaire components and their materialized assignments.
enum TaskCompletionFixture {
    typealias Publication = (UUID, UUID, UUID) async throws -> Void

    struct Assignment: Sendable {
        let task: TaskOccurrenceStore.Item
        let consent: UUID
        let study: UUID
        let checkpoint: UUID
    }

    struct ScheduleAvailability {
        var sameDay = false
        var dueOnEnrollment = false
        var includeFuture = false
    }

    static func decode<T: Decodable>(_ type: T.Type, from response: TestingHTTPResponse) throws -> T {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            try TroveDateTranscoder().decode(decoder.singleValueContainer().decode(String.self))
        }
        return try decoder.decode(type, from: Data(response.body.readableBytesView))
    }

    static func reader() async throws -> String {
        try await token(
            subject: "researcher-test-user", roles: [], groups: ["/Test Group/researcher", "/Test Group/data-reader"]
        )
    }

    /// Holds the study-editor grant, which excusing a task requires.
    static func editor() async throws -> String {
        try await token(
            subject: "researcher-test-user", roles: [], groups: ["/Test Group/researcher", "/Test Group/study-editor"]
        )
    }

    private static func schedule(
        component: UUID,
        availability: ScheduleAvailability,
        notify: Bool,
        reminder: Components.Schemas.ScheduleTime?,
        on app: Application
    ) async throws -> UUID {
        let daily = StudyDefinition.ComponentSchedule.ScheduleDefinition.repeated(
            .daily(hour: availability.sameDay ? 23 : 12), offset: .init(day: availability.sameDay ? 0 : 1)
        )
        var definitions: [(definition: StudyDefinition.ComponentSchedule.ScheduleDefinition, opensAtDue: Bool)] = [(daily, false)]
        if availability.dueOnEnrollment {
            definitions.insert((.once(.event(.enrollment)), false), at: 0)
        }
        if availability.includeFuture {
            definitions.append((.repeated(.daily(hour: 13), offset: .init(day: 1)), true))
        }
        var ids: [UUID] = []
        for (definition, opensAtDue) in definitions {
            let id = UUID()
            let data = StudyDefinition.ComponentSchedule(
                id: id,
                componentId: component,
                scheduleDefinition: definition,
                completionPolicy: opensAtDue ? .afterStart : (availability.sameDay ? .sameDay : .anytime),
                notifications: notify ? .enabled(thread: .task, time: try reminder.map { try .init($0) }) : .disabled
            )
            try await ComponentSchedule(componentId: component, scheduleData: data).create(on: app.db)
            ids.append(id)
        }
        return ids[0]
    }

    static func assign(
        app: Application,
        researcher: String?,
        finite: Bool = false,
        sameDay: Bool = false,
        dueOnEnrollment: Bool = false,
        includeFuture: Bool = false,
        notify: Bool = false,
        reminder: Components.Schemas.ScheduleTime? = nil,
        collectionRequirements: [CollectionRequirement] = [],
        publication: Publication? = nil,
        primaryQuestionnaire: QuestionnaireFixture? = nil,
        additionalQuestionnaire: QuestionnaireFixture? = nil,
        preparePrimary: ((UUID, UUID) async throws -> Void)? = nil
    ) async throws -> Assignment {
        try await ParticipantFixtures.createParticipant(on: app.db)
        let group = try await GroupFixtures.createGroup(on: app.db)
        let study = try await StudyFixtures.createStudy(on: app.db, groupId: group.requireId())
        if sameDay {
            // Leave several hours before the 23:00 due time, regardless of when the suite runs.
            let utc = try PublishedTaskPlan.calendar(timeZone: "UTC")
            let zone = utc.component(.hour, from: Date()) < 20 ? "UTC" : "America/Los_Angeles"
            study.enrollmentPeriod = .init(calendar: .gregorian, timeZone: zone)
        }
        if finite { study.enrollmentPeriod.duration = .init(day: 10) }
        study.consent[.enUS] = ConsentContent(title: "Consent", content: PublishedStudyFixtures.requiredConsentMarkdown)
        study.collectionRequirements = collectionRequirements
        try await study.save(on: app.db)
        let studyID = try study.requireId()
        let instrument = try primaryQuestionnaire ?? .init(
            name: "Questionnaire", bytes: QuestionnaireResponseValidationTests.questionnaire(), languages: ["en-US", "de"]
        )
        let bytes = instrument.bytes
        let component = try await Self.importQuestionnaire(instrument, studyID: studyID, app: app, researcher: researcher)
        try await preparePrimary?(studyID, component)
        if let additionalQuestionnaire {
            try await Self.addEnrollmentQuestionnaire(additionalQuestionnaire, studyID: studyID, app: app, researcher: researcher)
        }
        return try await publishAndEnroll(
            studyID: studyID,
            component: component,
            questionnaire: bytes,
            app: app,
            researcher: researcher,
            availability: .init(sameDay: sameDay, dueOnEnrollment: dueOnEnrollment, includeFuture: includeFuture),
            notify: notify,
            reminder: reminder,
            publication: publication,
            administrationLanguages: instrument.languages
        )
    }

    /// Schedules an existing Questionnaire component, approves the administration languages of its exact bytes,
    /// publishes the study and enrolls the consenting participant.
    static func publishAndEnroll(
        studyID: UUID,
        component: UUID,
        questionnaire bytes: Data,
        app: Application,
        researcher: String?,
        availability: ScheduleAvailability = .init(),
        notify: Bool = false,
        reminder: Components.Schemas.ScheduleTime? = nil,
        publication: Publication? = nil,
        administrationLanguages: [String] = ["en-US", "de"]
    ) async throws -> Assignment {
        let schedule = try await Self.schedule(component: component, availability: availability, notify: notify, reminder: reminder, on: app)
        try await Self.approveLanguages(
            administrationLanguages, instrument: (component, bytes), studyID: studyID, app: app, researcher: researcher
        )
        try await publish(studyID: studyID, app: app, researcher: researcher, publication: publication)
        return try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
            let enrollment = try await app.grove[ParticipantEnrollmentService.self].enroll(studyId: studyID, invitationCode: nil)
            let consent = try await ClinicalEventStoreTests.acceptConsent(enrollmentID: enrollment.requireID(), on: app)
            let snapshot = try await drain(app.grove[ConsentService.self], enrollment: enrollment.requireID(), from: nil)
            let task = try #require(snapshot.items.sorted { $0.dueAt < $1.dueAt }.first { $0.scheduleId == schedule.uuidString.lowercased() })
            return try Assignment(task: task, consent: consent.requireID(), study: studyID, checkpoint: snapshot.checkpoint)
        }
    }

    static func publish(studyID: UUID, app: Application, researcher: String?, publication: Publication? = nil) async throws {
        let draft = try #require(try await Study.find(studyID, on: app.db))
        let validation = try await app.sendRequest(.POST, "\(apiBasePath)/studies/\(studyID)/draft/validations") { request in
            request.bearerAuth(researcher)
            request.headers.replaceOrAdd(name: "If-Match", value: "\"\(draft.draftRevision)\"")
        }
        let report = try Self.decode(Components.Schemas.StudyDraftValidation.self, from: validation)
        try #require(validation.status == .created, "Publication blockers: \(report.blockers); advisories: \(report.advisories)")
        let candidate = try #require(report.candidate)
        if let publication {
            try await publication(studyID, report.draftRevision.requireId(), candidate.id.requireId())
            return
        }
        let published = try await app.sendRequest(.POST, "\(apiBasePath)/studies/\(studyID)/publish") { request in
            request.bearerAuth(researcher)
            request.headers.replaceOrAdd(name: "If-Match", value: "\"\(report.draftRevision)\"")
            try request.encodeJSONBody(Components.Schemas.StudyPublicationInput(validationId: candidate.id))
        }
        try #require(published.status == .created)
    }

    static func failAudit(_ action: AuditEvent.Action, on app: Application) async throws {
        let sql = try #require(app.db as? any SQLDatabase)
        if app.db is any PostgresDatabase {
            try await sql.raw(
                """
                CREATE TRIGGER reject_task_audit BEFORE INSERT ON audit_events FOR EACH ROW
                WHEN (NEW.action = \(literal: action.rawValue)) EXECUTE FUNCTION trove_reject_audit_mutation()
                """
            )
                .run()
        } else {
            try await sql.raw(
                """
                CREATE TRIGGER reject_task_audit BEFORE INSERT ON audit_events WHEN NEW.action = \(literal: action.rawValue)
                BEGIN SELECT RAISE(ABORT, 'Synthetic audit failure'); END
                """
            )
                .run()
        }
    }

    /// Starts the session in the given language and checks that a second device cannot switch it to another one.
    static func start(_ task: TaskOccurrenceStore.Item, on app: Application, language: String = "en-US") async throws
        -> Components.Schemas.TaskSession {
        let service = app.grove[ConsentService.self]
        let tag = "\"\(task.version)\""
        let session = try await service.startTaskSession(task: task.id, tag: tag, language: try #require(LanguageTag(rawValue: language)))
        let other = try #require(LanguageTag(rawValue: language == "de" ? "en-US" : "de"))
        #expect(await refuses(.conflict) { try await service.startTaskSession(task: task.id, tag: tag, language: other) })
        return session
    }

    static func response(for session: Components.Schemas.TaskSession, authored: String? = nil, identifier: String = "synthetic-1") throws -> Data {
        var json = try #require(JSONSerialization.jsonObject(with: QuestionnaireResponseValidationTests.response()) as? [String: Any])
        json["language"] = session.language.rawValue
        json["identifier"] = ["system": "https://responses.trove.test/id", "value": identifier]
        json["subject"] = [
            "type": "Patient", "identifier": ["system": session.subjectIdentifier.system, "value": session.subjectIdentifier.value]
        ]
        json["authored"] = authored ?? authoredTimestamp(at: TaskClock.now())
        return try JSONSerialization.data(withJSONObject: json)
    }

    /// Choose a representable authored time that has arrived even when the test clock is frozen.
    static func authoredTimestamp(at now: Date) -> String {
        let second = now.flooredToSecond
        let micros = Int((now.timeIntervalSince(second) * 1_000_000).rounded(.down))
        let whole = second.formatted(.iso8601).dropLast()
        return "\(whole).\(String(format: "%06d", micros))Z"
    }

    static func complete(
        _ task: String, session: Components.Schemas.TaskSession, bytes: Data, on app: Application, command: UUID = UUID()
    ) async throws -> Components.Schemas.TaskCompletionReceipt {
        try await app.grove[ConsentService.self].completeTask(
            task: task,
            session: session.id.requireId(),
            command: command,
            body: HTTPBody(bytes),
            publications: app.grove[PublishedStudyService.self]
        )
    }

    static func attempt<Value: Sendable>(_ body: @Sendable () async throws -> Value) async -> Result<Value, any Error> {
        do {
            return .success(try await body())
        } catch {
            return .failure(error)
        }
    }

    /// Whether `body` fails with exactly this server status, so an unexpected 500 does not pass as a refusal.
    static func refuses(_ status: HTTPResponse.Status, _ body: () async throws -> some Any) async -> Bool {
        do {
            _ = try await body()
            return false
        } catch {
            return (error as? TroveServer.ServerError)?.status == status
        }
    }

    static func count(_ table: String, on app: Application) async throws -> Int {
        let sql = try #require(app.db as? any SQLDatabase)
        return try await sql.raw("SELECT id FROM \(unsafeRaw: table)").all().count
    }

    static func visible(_ task: TaskOccurrenceStore.Item, on app: Application) async throws -> TaskOccurrenceStore.Item {
        try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
            let snapshot = try await drain(app.grove[ConsentService.self], enrollment: task.enrollmentId.requireId(), from: nil)
            return try #require(snapshot.items.first { $0.id == task.id })
        }
    }

    static func stored(_ task: String, on app: Application) async throws -> (version: Int64, projection: String) {
        let sql = try #require(app.db as? any SQLDatabase)
        let row = try #require(try await sql.raw("SELECT assigned_version, projection FROM task_occurrences WHERE id = \(bind: task)").first())
        return try (row.decode(column: "assigned_version", as: Int64.self), row.decode(column: "projection", as: String.self))
    }
}


extension TaskCompletionFixture {
    struct QuestionnaireFixture {
        let name: String
        let bytes: Data
        let languages: [String]
    }

    private static func importQuestionnaire(
        _ instrument: QuestionnaireFixture, studyID: UUID, app: Application, researcher: String?
    ) async throws -> UUID {
        let study = try #require(try await Study.find(studyID, on: app.db))
        let imported = try await app.sendRequest(.POST, "\(apiBasePath)/studies/\(studyID)/components/questionnaire") { request in
            request.bearerAuth(researcher)
            request.headers.replaceOrAdd(name: "If-Match", value: "\"\(study.draftRevision)\"")
            try request.encodeJSONBody(Components.Schemas.QuestionnaireComponentInput(
                name: instrument.name,
                data: .init(questionnaire: String(decoding: instrument.bytes, as: UTF8.self)),
                administrationLanguages: instrument.languages
            ))
        }
        try #require(imported.status == .created)
        return try Self.decode(Components.Schemas.QuestionnaireComponentResponse.self, from: imported).id.requireId()
    }

    private static func addEnrollmentQuestionnaire(
        _ instrument: QuestionnaireFixture, studyID: UUID, app: Application, researcher: String?
    ) async throws {
        let component = try await importQuestionnaire(instrument, studyID: studyID, app: app, researcher: researcher)
        _ = try await schedule(component: component, availability: .init(dueOnEnrollment: true), notify: false, reminder: nil, on: app)
        try await approveLanguages(
            instrument.languages, instrument: (component, instrument.bytes), studyID: studyID, app: app, researcher: researcher
        )
    }

    private static func approveLanguages(
        _ administrationLanguages: [String],
        instrument: (component: UUID, bytes: Data),
        studyID: UUID,
        app: Application,
        researcher: String?
    ) async throws {
        for language in administrationLanguages {
            let approval = try await app.sendRequest(.POST, "\(apiBasePath)/studies/\(studyID)/components/\(instrument.component)/language-approvals") { request in
                request.bearerAuth(researcher)
                try request.encodeJSONBody(["sha256": FHIRValidationClient.digest(instrument.bytes), "language": language])
            }
            try #require(approval.status == .created)
        }
    }

    static func startHTTPSession(_ task: TaskOccurrenceStore.Item, owner: String, language: String, on app: Application) async throws
        -> Components.Schemas.TaskSession {
        let started = try await app.sendRequest(.POST, "\(apiBasePath)/participant/tasks/\(task.id)/session") { request in
            request.bearerAuth(owner)
            request.headers.replaceOrAdd(name: "If-Match", value: "\"\(task.version)\"")
            try request.encodeJSONBody(["id": UUID().uuidString, "language": language, "startedAt": TroveDateTranscoder().encode(TaskClock.now())])
        }
        try #require(started.status == .ok)
        return try decode(Components.Schemas.TaskSession.self, from: started)
    }

    // swiftlint:disable:next function_parameter_count
    static func completeHTTP(
        _ task: String, session: Components.Schemas.TaskSession, bytes: Data, bearer: String, command: UUID, on app: Application
    ) async throws -> TestingHTTPResponse {
        try await app.sendRequest(.POST, "\(apiBasePath)/participant/tasks/\(task)/completion") { request in
            request.bearerAuth(bearer)
            request.headers.replaceOrAdd(name: "If-Match", value: "\"\(session.id.lowercased())\"")
            request.headers.replaceOrAdd(name: "Idempotency-Key", value: command.uuidString)
            request.headers.replaceOrAdd(name: "Content-Type", value: "application/octet-stream")
            request.body.writeBytes(bytes)
        }
    }
}


extension ConsentService {
    /// A session the device starts now with a new ID, as the participant app does.
    func startTaskSession(task: String, tag: String, language: LanguageTag) async throws -> Components.Schemas.TaskSession {
        try await startTaskSession(task: task, tag: tag, session: UUID(), language: language, startedAt: TaskClock.now())
    }

    /// A failure the device reports at the time it happened.
    func failTask(task: String, session: UUID, command: UUID) async throws -> TaskFailureReceipt {
        try await failTask(task: task, session: session, command: command, failedAt: TaskClock.now())
    }
}


extension TaskCompletionFixture {
    struct TaskSnapshot {
        let items: [TaskOccurrenceStore.Item]
        let invalidated: [String]
        let checkpoint: UUID
    }

    /// Follows every continuation of a task stream and returns its items, removals and final checkpoint.
    static func drain(_ service: ConsentService, enrollment: UUID, from cursor: UUID?) async throws -> TaskSnapshot {
        var items: [TaskOccurrenceStore.Item] = []
        var invalidated: [String] = []
        var next = cursor
        while true {
            let page = try await service.taskPage(enrollmentID: enrollment, cursor: next, limit: 100)
            items += page.items
            invalidated += page.invalidated
            guard let continuation = page.nextCursor.flatMap(UUID.init(uuidString:)) else {
                return try .init(items: items, invalidated: invalidated, checkpoint: #require(page.checkpoint.flatMap(UUID.init(uuidString:))))
            }
            next = continuation
        }
    }
}


extension TaskCompletionFixture {
    static func token(
        subject: String = "test-participant", roles: [String] = [TestApp.participantRole], groups: [String] = []
    ) async throws -> String {
        let keys = JWTKeyCollection()
        await keys.add(hmac: HMACKey(from: TestApp.testSecret), digestAlgorithm: .sha256, kid: "test-key")
        // Participants sign in to the participant realm through the app, researchers to the researcher realm.
        let participant = roles.contains(TestApp.participantRole)
        return try await TestApp.signToken(
            keys: keys,
            realm: participant ? .participant : .researcher,
            subject: subject,
            roles: roles,
            groups: groups,
            clientID: participant ? "trove-app" : "trove-web"
        )
    }
}
