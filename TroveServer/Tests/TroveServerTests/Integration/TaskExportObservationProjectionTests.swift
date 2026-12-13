// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import GroveStudyDefinition
import SQLKit
import Testing
import TroveAPIServer
@testable import TroveServer
import VaporTesting


struct TaskExportObservationProjectionTests {
    private typealias Fixture = TaskCompletionFixture

    enum IneligibleExtraction: CaseIterable {
        case absent, unsupportedRelationship, providerOnly
    }

    private static func fixture(_ name: String) throws -> Data {
        let url = try #require(Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "HomeVitals"))
        return try Data(contentsOf: url)
    }

    private static func enroll(app: Application, researcher: String?, questionnaire: Data? = nil) async throws -> Fixture.Assignment {
        try await ParticipantFixtures.createParticipant(on: app.db)
        let group = try await GroupFixtures.createGroup(on: app.db)
        let study = try await StudyFixtures.createStudy(on: app.db, groupId: group.requireId())
        study.consent[.enUS] = ConsentContent(title: "Consent", content: PublishedStudyFixtures.requiredConsentMarkdown)
        try await study.save(on: app.db)
        let studyID = try study.requireId()
        let bytes = try questionnaire ?? fixture("questionnaire")
        let imported = try await app.sendRequest(.POST, "\(apiBasePath)/studies/\(studyID)/components/questionnaire") { request in
            request.bearerAuth(researcher)
            request.headers.replaceOrAdd(name: "If-Match", value: "\"\(study.draftRevision)\"")
            try request.encodeJSONBody(Components.Schemas.QuestionnaireComponentInput(
                name: "Home Vitals",
                data: .init(questionnaire: String(decoding: bytes, as: UTF8.self)),
                administrationLanguages: ["en-US"]
            ))
        }
        try #require(imported.status == .created)
        let component = try Fixture.decode(Components.Schemas.QuestionnaireComponentResponse.self, from: imported).id.requireId()
        return try await Fixture.publishAndEnroll(
            studyID: studyID,
            component: component,
            questionnaire: bytes,
            app: app,
            researcher: researcher,
            availability: .init(dueOnEnrollment: true),
            administrationLanguages: ["en-US"]
        )
    }

    private static func accept(
        _ assignment: Fixture.Assignment, on app: Application, withAuthor: Bool = true
    ) async throws -> (receipts: [Components.Schemas.TaskCompletionReceipt], response: Data) {
        try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
            let service = app.grove[ConsentService.self]
            let page = try await service.taskPage(enrollmentID: assignment.task.enrollmentId.requireId(), cursor: nil, limit: 100)
            let tasks = Array(page.items.filter { $0.opensAt <= TaskClock.now() && $0.state == .assigned }.prefix(2))
            try #require(tasks.count == 2)
            let sessions = try await start(tasks, on: app)
            let authored = Fixture.authoredTimestamp(at: TaskClock.now())
            let response = try body(for: sessions[0], authored: authored, withAuthor: withAuthor)
            var receipts: [Components.Schemas.TaskCompletionReceipt] = []
            for (task, session) in zip(tasks, sessions) {
                let command = UUID()
                let first = try await Fixture.complete(task.id, session: session, bytes: response, on: app, command: command)
                let retry = try await Fixture.complete(task.id, session: session, bytes: response, on: app, command: command)
                #expect(retry == first)
                #expect(first.responseSHA256 == FHIRValidationClient.digest(response))
                receipts.append(first)
            }
            return (receipts, response)
        }
    }

    private static func start(_ tasks: [TaskOccurrenceStore.Item], on app: Application) async throws -> [Components.Schemas.TaskSession] {
        var sessions: [Components.Schemas.TaskSession] = []
        for task in tasks {
            sessions.append(try await Fixture.start(task, on: app))
        }
        return sessions
    }

    private static func body(for session: Components.Schemas.TaskSession, authored: String, withAuthor: Bool = true) throws -> Data {
        var response = try #require(JSONSerialization.jsonObject(with: fixture("questionnaire-response")) as? [String: Any])
        let subject: [String: Any] = [
            "type": "Patient", "identifier": ["system": session.subjectIdentifier.system, "value": session.subjectIdentifier.value]
        ]
        response["subject"] = subject
        response["author"] = withAuthor ? subject : nil
        response["authored"] = authored
        return try JSONSerialization.data(withJSONObject: response, options: [.sortedKeys])
    }

    @Test
    func queuesEachEligibleReceiptOnceAcrossRetries() async throws {
        try await PublicationWorkflowFixtures.withApp(validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let assignment = try await Self.enroll(app: app, researcher: researcher)
            let accepted = try await Self.accept(assignment, on: app)
            #expect(accepted.receipts[0].id != accepted.receipts[1].id)
            let receiptIDs = try Set(accepted.receipts.map { try $0.id.requireId() })
            #expect(try await Self.queuedReceipts(on: app) == receiptIDs)
        }
    }
}


extension TaskExportObservationProjectionTests {
    @Test(arguments: IneligibleExtraction.allCases)
    func acceptsAuthorlessResponseWithoutQueueing(ineligible: IneligibleExtraction) async throws {
        let questionnaire = try Self.questionnaireWithoutSupportedExtraction(ineligible)
        try await PublicationWorkflowFixtures.withApp(validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let assignment = try await Self.enroll(app: app, researcher: researcher, questionnaire: questionnaire)
            let accepted = try await Self.accept(assignment, on: app, withAuthor: false)
            let response = try #require(JSONSerialization.jsonObject(with: accepted.response) as? [String: Any])
            #expect(response["author"] == nil)
            #expect(accepted.receipts.count == 2)
            #expect(try await Self.queuedReceipts(on: app).isEmpty)
        }
    }

    @Test
    func auditFailureRollsBackAnEligibleReceiptAndItsQueueRow() async throws {
        try await PublicationWorkflowFixtures.withApp(validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let assignment = try await Self.enroll(app: app, researcher: researcher)
            try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                let session = try await Fixture.start(assignment.task, on: app)
                let response = try Self.body(for: session, authored: Fixture.authoredTimestamp(at: TaskClock.now()))
                let before = try await Fixture.stored(assignment.task.id, on: app)
                try await Fixture.failAudit(.taskCompletionAccepted, on: app)
                await #expect(throws: (any Error).self) {
                    try await Fixture.complete(assignment.task.id, session: session, bytes: response, on: app)
                }
                #expect(try await Fixture.count("task_completions", on: app) == 0)
                #expect(try await Self.queuedReceipts(on: app).isEmpty)
                let after = try await Fixture.stored(assignment.task.id, on: app)
                #expect(after.version == before.version && after.projection == before.projection)
                let sql = try #require(app.db as? any SQLDatabase)
                let retained = try await sql.raw("SELECT id FROM stored_artifacts WHERE purpose = 'taskResponse' AND state = 'retained'").all()
                #expect(retained.isEmpty)
            }
        }
    }

    @Test
    func withdrawalBetweenValidationAndAcceptancePreventsEligibleEnqueue() async throws {
        let storage = PublicationStorage()
        try await PublicationWorkflowFixtures.withApp(storageProvider: storage, validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let assignment = try await Self.enroll(app: app, researcher: researcher)
            try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                let session = try await Fixture.start(assignment.task, on: app)
                let response = try Self.body(for: session, authored: Fixture.authoredTimestamp(at: TaskClock.now()))
                let enrollment = try assignment.task.enrollmentId.requireId()
                await storage.afterNextUpload {
                    _ = try await app.grove[ParticipantEnrollmentService.self].withdraw(enrollmentId: enrollment)
                }
                #expect(await Fixture.refuses(.conflict) {
                    try await Fixture.complete(assignment.task.id, session: session, bytes: response, on: app)
                })
                #expect(try await Fixture.count("task_completions", on: app) == 0)
                #expect(try await Self.queuedReceipts(on: app).isEmpty)
            }
        }
    }
}


extension TaskExportObservationProjectionTests {
    private static func queuedReceipts(on app: Application) async throws -> Set<UUID> {
        let sql = try #require(app.db as? any SQLDatabase)
        let rows = try await sql.raw("SELECT completion_id, source_id, clinical_event_id FROM task_observation_derivations").all()
        for row in rows {
            #expect(try row.decode(column: "source_id", as: UUID?.self) == nil)
            #expect(try row.decode(column: "clinical_event_id", as: UUID?.self) == nil)
        }
        return try Set(rows.map { try $0.decode(column: "completion_id", as: UUID.self) })
    }

    private static func questionnaireWithoutSupportedExtraction(_ ineligible: IneligibleExtraction) throws -> Data {
        func edit(_ original: [String: Any]) -> [String: Any] {
            var node = original
            if let markers = node["extension"] as? [[String: Any]] {
                let url = "http://hl7.org/fhir/uv/sdc/StructureDefinition/sdc-questionnaire-observationExtract"
                var retained = markers.filter { $0["url"] as? String != url }
                if node["linkId"] as? String == "body-weight" {
                    switch ineligible {
                    case .absent:
                        break
                    case .unsupportedRelationship:
                        retained.append(["url": url, "valueCode": "derived"])
                    case .providerOnly:
                        retained.append(["url": url, "valueBoolean": true])
                        node["code"] = [["system": "http://loinc.org", "code": "73708-0"]]
                    }
                }
                node["extension"] = retained.isEmpty ? nil : retained
            }
            if let items = node["item"] as? [[String: Any]] {
                node["item"] = items.map(edit)
            }
            return node
        }
        let original = try #require(JSONSerialization.jsonObject(with: fixture("questionnaire")) as? [String: Any])
        return try JSONSerialization.data(withJSONObject: edit(original), options: [.sortedKeys])
    }
}
