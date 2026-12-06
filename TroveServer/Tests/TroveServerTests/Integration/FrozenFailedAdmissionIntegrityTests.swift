// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit
import Testing
import TroveAPITypes
@testable import TroveServer
import VaporTesting


struct FrozenFailedAdmissionIntegrityTests {
    private typealias Fixture = TaskCompletionFixture

    enum Mutation: CaseIterable {
        case wrongSubject
        case startOutsideWindow
        case startBeforeConsent
        case unassignedLanguage
        case wrongTranslationApproval
        case wrongBaseApproval
        case missingApproval
    }

    @Test(arguments: Mutation.allCases, [false, true])
    func invalidAdmissionRefusesCaptureAndReplay(_ mutation: Mutation, completed: Bool) async throws {
        try await PublicationWorkflowFixtures.withApp(validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let assignment = try await Fixture.assign(app: app, researcher: researcher)
            let consent = try #require(try await EnrollmentConsent.find(assignment.consent, on: app.db))
            let acceptedAt = try #require(consent.createdAt)
            let sql = try #require(app.db as? any SQLDatabase)
            let task = try await Self.occurrence(for: mutation, assignment: assignment, acceptedAt: acceptedAt, on: app.db)
            let language = mutation == .wrongTranslationApproval ? "de" : "en-US"
            let session = try await Self.recordOutcome(task, language: language, completed: completed, on: app)
            if mutation == .startOutsideWindow {
                try #require(acceptedAt < task.opensAt)
            }
            if mutation == .startBeforeConsent {
                try #require(TaskWindow(task).admits(acceptedAt.addingTimeInterval(-60)))
            }
            let bearer = try await FrozenTaskExportTests.exporter()
            let path = try await FrozenTaskExportTests.create(assignment.study, app: app, bearer: bearer)
            let jobCount = try await Fixture.count("study_export_jobs", on: app)

            let row = try #require(try await sql.raw("SELECT evidence FROM task_sessions WHERE task_id = \(bind: task.id)").first())
            let evidence = try row.decode(column: "evidence", as: String.self)
            let otherApproval = try await Self.approval(for: task, language: language == "de" ? "en-US" : "de", on: app)
            let changed = try Self.mutate(evidence, with: mutation, session: session, acceptedAt: acceptedAt, otherApproval: otherApproval)
            try await TaskHistoryFixture.corruptSession(on: app.db, update: "UPDATE task_sessions SET evidence = \(bind: changed) WHERE task_id = \(bind: task.id)")

            let replay = try await app.sendRequest(.GET, path) { $0.bearerAuth(bearer) }
            #expect(replay.status == .forbidden)
            let capture = try await FrozenStudyExportTests.create(study: assignment.study, request: UUID(), app: app, bearer: bearer)
            #expect(capture.status == .forbidden)
            #expect(try await Fixture.count("study_export_jobs", on: app) == jobCount)
        }
    }

    @Test
    func historicalTranslationFailureExportsAfterRevocationAndAdoptionUntilWithdrawal() async throws {
        try await PublicationWorkflowFixtures.withApp(validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let assignment = try await Fixture.assign(app: app, researcher: researcher)
            let task = assignment.task
            let session = try await Self.recordOutcome(task, language: "de", completed: false, on: app)
            let bearer = try await FrozenTaskExportTests.exporter()
            let beforeAdoption = try await FrozenTaskExportTests.create(assignment.study, app: app, bearer: bearer)

            let approval = try await Self.approval(for: task, language: "de", on: app)
            let component = task.componentId
            let revokePath = "\(apiBasePath)/studies/\(assignment.study)/components/\(component)/language-approvals/\(approval)/revoke"

            try await Fixture.publish(studyID: assignment.study, app: app, researcher: researcher)
            let adopted = try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                try await ClinicalEventStoreTests.acceptConsent(enrollmentID: task.enrollmentId.requireId(), on: app, revision: task.revision + 1)
            }
            let adoptedAt = try #require(adopted.createdAt)
            try #require(session.startedAt < adoptedAt)
            let revoked = try await app.sendRequest(.POST, revokePath) { $0.bearerAuth(researcher) }
            try #require(revoked.status == .ok)
            let revocation = try Fixture.decode(Components.Schemas.QuestionnaireLanguageApproval.self, from: revoked)
            #expect(try #require(revocation.revokedAt) > session.startedAt)

            let replay = try await app.sendRequest(.GET, beforeAdoption) { $0.bearerAuth(bearer) }
            #expect(replay.status == .ok)
            let afterAdoption = try await FrozenTaskExportTests.create(assignment.study, app: app, bearer: bearer)
            let export = try await FrozenTaskExportTests.execute(afterAdoption, app: app, bearer: bearer)
            let member = try #require(export.members.first { $0.bundleId == task.id })
            #expect(member.taskStatus == .failed)
            #expect(member.publicationRevisions == [task.revision])

            _ = try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                try await app.grove[ParticipantEnrollmentService.self].withdraw(enrollmentId: task.enrollmentId.requireId())
            }
            let withdrawn = try await app.sendRequest(.GET, afterAdoption) { $0.bearerAuth(bearer) }
            #expect(withdrawn.status == .forbidden)
        }
    }
}


extension FrozenFailedAdmissionIntegrityTests {
    private static func approval(for task: TaskOccurrenceStore.Item, language: String, on app: Application) async throws -> UUID {
        let publication = try #require(try await PublishedStudy.find(task.publicationId.requireId(), on: app.db))
        let component = try task.componentId.requireId()
        let instrument = try #require(publication.instruments.first { $0.componentID == component })
        return try #require(instrument.administrationLanguages.first { $0.language == language }).approvalID
    }

    private static func recordOutcome(
        _ task: TaskOccurrenceStore.Item, language: String, completed: Bool, on app: Application
    ) async throws -> Components.Schemas.TaskSession {
        let owner = try await Fixture.token()
        let session = try await Fixture.startHTTPSession(task, owner: owner, language: language, on: app)
        if completed {
            let response = try await Fixture.completeHTTP(
                task.id, session: session, bytes: Fixture.response(for: session), bearer: owner, command: UUID(), on: app
            )
            try #require(response.status == .ok)
            return session
        }
        let failure = try await app.sendRequest(.POST, "\(apiBasePath)/participant/tasks/\(task.id)/failure") { request in
            request.bearerAuth(owner)
            request.headers.replaceOrAdd(name: "If-Match", value: "\"\(session.id)\"")
            request.headers.replaceOrAdd(name: "Idempotency-Key", value: UUID().uuidString)
            try request.encodeJSONBody(["failedAt": TroveDateTranscoder().encode(TaskClock.now())])
        }
        try #require(failure.status == .ok)
        return session
    }

    private static func occurrence(
        for mutation: Mutation, assignment: Fixture.Assignment, acceptedAt: Date, on database: any Database
    ) async throws -> TaskOccurrenceStore.Item {
        var task = assignment.task
        // Separate the opening and consent acceptance so each time mutation violates only one interval.
        switch mutation {
        case .wrongSubject, .unassignedLanguage, .wrongTranslationApproval, .wrongBaseApproval, .missingApproval: return task
        case .startOutsideWindow: task.opensAt = acceptedAt.addingTimeInterval(0.000_1)
        case .startBeforeConsent: task.opensAt = acceptedAt.addingTimeInterval(-120)
        }
        let projection = try TaskOccurrenceStore.encode(task)
        try await TaskHistoryFixture.corruptAssignment(on: database, update: "UPDATE task_occurrences SET projection = \(bind: projection) WHERE id = \(bind: task.id)")
        return task
    }

    private static func mutate(
        _ json: String, with mutation: Mutation, session: Components.Schemas.TaskSession, acceptedAt: Date, otherApproval: UUID
    ) throws -> String {
        var evidence = try #require(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        switch mutation {
        case .wrongSubject:
            evidence["subjectIdentifier"] = ["system": session.subjectIdentifier.system, "value": UUID().uuidString.lowercased()]
        case .startOutsideWindow:
            let beforeOpening = acceptedAt
            evidence["startedAt"] = beforeOpening.timeIntervalSinceReferenceDate
        case .startBeforeConsent:
            let beforeConsent = acceptedAt.addingTimeInterval(-60)
            evidence["startedAt"] = beforeConsent.timeIntervalSinceReferenceDate
        case .unassignedLanguage:
            evidence["language"] = "fr"
        case .wrongTranslationApproval, .wrongBaseApproval:
            let recorded = try #require((evidence["approvalID"] as? String).flatMap(UUID.init(uuidString:)))
            try #require(recorded != otherApproval)
            evidence["approvalID"] = otherApproval.uuidString
        case .missingApproval:
            evidence.removeValue(forKey: "approvalID")
        }
        return String(decoding: try JSONSerialization.data(withJSONObject: evidence), as: UTF8.self)
    }
}
