// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import Testing
import TroveAPIServer
import TroveAPITypes
@testable import TroveServer
import VaporTesting


struct FrozenTaskExportCapacityTests {
    private typealias Fixture = TaskCompletionFixture

    private static func submit(
        _ task: TaskOccurrenceStore.Item, owner: String, on app: Application
    ) async throws -> Components.Schemas.TaskCompletionReceipt {
        let session = try await Fixture.startHTTPSession(task, owner: owner, language: "de", on: app)
        var bytes = try Fixture.response(for: session, identifier: task.id)
        // Individually valid retained responses whose combined exact bytes exceed the old 96 KiB export budget.
        bytes.append(Data(repeating: UInt8(ascii: " "), count: 52 * 1024))
        let response = try await Fixture.completeHTTP(task.id, session: session, bytes: bytes, bearer: owner, command: UUID(), on: app)
        try #require(response.status == .ok)
        return try Fixture.decode(Components.Schemas.TaskCompletionReceipt.self, from: response)
    }

    @Test
    func frozenArchiveReadsRetainedResponsesOneAtATime() async throws {
        let capacity = try CollectionCapacityConfiguration(environment: [
            "STUDY_EXPORT_MAX_BUNDLE_BYTES": "1024",
            "STUDY_EXPORT_MAX_PAGE_BYTES": "98304"
        ])
        let validator = QuestionnaireWorkerReply.validator()
        try await PublicationWorkflowFixtures.withApp(validator: validator, collectionCapacity: capacity) { app, researcher in
            let assignment = try await Fixture.assign(app: app, researcher: researcher)
            let owner = try await Fixture.token()
            let first = try await Self.submit(assignment.task, owner: owner, on: app)
            let page = try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                try await app.grove[ConsentService.self].taskPage(
                    enrollmentID: assignment.task.enrollmentId.requireId(), cursor: nil, limit: 10
                )
            }
            let next = try #require(page.items.first { $0.state == .assigned })
            let second = try await Self.submit(next, owner: owner, on: app)
            let exporter = try await FrozenTaskExportTests.exporter()
            let path = try await FrozenTaskExportTests.create(assignment.study, app: app, bearer: exporter)
            let archive = try await FrozenTaskExportTests.execute(path, app: app, bearer: exporter)
            for kind in [Components.Schemas.FrozenExportMember.KindPayload.definitions, .task] {
                #expect(archive.members.contains { $0.kind == kind && $0.byteCount > capacity.export.bundleBytes })
            }
            let replay = try await FrozenTaskExportTests.execute(path, app: app, bearer: exporter)
            #expect(replay.data == archive.data)
            let resources = try FrozenStudyExportTests.lines(archive.data)
            for (task, receipt) in [(assignment.task, first), (next, second)] {
                let line = try FrozenStudyExportTests.task(resources, id: task.id)
                let result = try #require(line.resources.last)
                #expect(result["id"]?.string == receipt.id.lowercased())
                let version = try await FrozenTaskExportTests.completionVersion(receipt, on: app)
                try await FrozenTaskExportTests.checkImmutableAssignment(task, outcomeVersion: version, on: app)
                #expect(result["meta"]?["versionId"]?.string == String(version))
                #expect(result["item"]?.array?.last?["answer"]?.array?.first?["valueCoding"]?["code"]?.string == "coffee")
                let occurrence = try #require(line.resources.first)
                try FrozenStudyExportTests.checkPublishedQuestionnaire(in: archive.data, assignment: task, task: occurrence)
            }
        }
    }
}
