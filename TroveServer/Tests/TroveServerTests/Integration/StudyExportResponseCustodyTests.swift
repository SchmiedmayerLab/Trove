// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit
import Testing
@testable import TroveServer
import VaporTesting


struct StudyExportResponseCustodyTests {
    @Test(.enabled(if: Environment.get("TROVE_TEST_POSTGRES_PORT") != nil))
    func readyDisclosureHoldsResponseCustodyUntilCommit() async throws {
        try await PublicationWorkflowFixtures.withApp(validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let assignment = try await TaskCompletionFixture.assign(app: app, researcher: researcher)
            let task = assignment.task
            let receipt = try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                let session = try await TaskCompletionFixture.start(task, on: app)
                let bytes = try TaskCompletionFixture.response(for: session)
                return try await TaskCompletionFixture.complete(task.id, session: session, bytes: bytes, on: app)
            }
            let sql = try #require(app.db as? any SQLDatabase)
            let completionID = try receipt.id.requireId()
            let row = try #require(try await sql.raw("SELECT response_artifact_id FROM task_completions WHERE id = \(bind: completionID)").first())
            let artifact = try row.decode(column: "response_artifact_id", as: UUID.self)
            let probe: SQLQueryString = "SELECT id FROM stored_artifacts WHERE id = \(bind: artifact) FOR NO KEY UPDATE SKIP LOCKED"
            let bearer = try await FrozenTaskExportTests.exporter()
            let path = try await FrozenTaskExportTests.create(assignment.study, app: app, bearer: bearer)
            let ready = try await FrozenTaskExportTests.execute(path, app: app, bearer: bearer)
            let id = try ready.manifest.id.requireId()
            try await AuthContext.$current.withValue(StudyExportOmissionCountTests.downloadResearcher) {
                try await app.grove[StudyService.self].withStudyExport(studyID: assignment.study, id: id, part: "download") { job in
                    _ = try await job.archiveDescriptor()
                    // Use the pool outside the disclosure transaction to probe a non-key writer's lock.
                    let locked = try await sql.raw(probe).first()
                    #expect(locked == nil)
                }
            }
            let released = try await sql.raw(probe).first()
            #expect(try released?.decode(column: "id", as: UUID.self) == artifact)
        }
    }
}
