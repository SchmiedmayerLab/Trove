// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import Testing
import TroveAPIServer
import TroveAPITypes
@testable import TroveServer
import VaporTesting


struct FrozenTaskLateExportTests {
    private typealias Fixture = TaskCompletionFixture

    private static func complete(
        _ task: TaskOccurrenceStore.Item, cutoff: Date, early: Bool, on app: Application
    ) async throws -> Components.Schemas.TaskCompletionReceipt {
        let opens = task.opensAt
        // The device may confirm early, then submit the same response when the server reaches its authored time.
        let sync = early ? opens.addingTimeInterval(-120) : cutoff.addingTimeInterval(3 * 86_400)
        let startedAt = early ? opens.addingTimeInterval(10) : cutoff.addingTimeInterval(-300)
        let authored = early ? opens.addingTimeInterval(40) : cutoff.addingTimeInterval(-60)
        return try await TaskClock.$now.withValue({ sync }) {
            try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                let session = try await app.grove[ConsentService.self].startTaskSession(
                    task: task.id,
                    tag: "\"\(task.version)\"",
                    session: UUID(),
                    language: try #require(LanguageTag(rawValue: "en-US")),
                    startedAt: startedAt
                )
                let bytes = try Fixture.response(for: session, authored: TroveDateTranscoder().encode(authored))
                let command = UUID()
                if early {
                    #expect(await Fixture.refuses(.conflict) {
                        try await Fixture.complete(task.id, session: session, bytes: bytes, on: app, command: command)
                    })
                    #expect(try await Fixture.count("task_completions", on: app) == 0)
                }
                let acceptance = early ? authored : sync
                return try await TaskClock.$now.withValue({ acceptance }) {
                    try await Fixture.complete(task.id, session: session, bytes: bytes, on: app, command: command)
                }
            }
        }
    }

    /// A response can arrive after the cutoff or retry at the authored time after an early sync.
    /// An export frozen while the occurrence was ready stays readable.
    @Test(arguments: [false, true])
    func completionExportsAndKeepsEarlierExportsReadable(early: Bool) async throws {
        try await PublicationWorkflowFixtures.withApp(validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let assignment = try await Fixture.assign(app: app, researcher: researcher)
            let task = try await ParticipantTaskOutcomeTests.sameDayOccurrence(
                like: assignment.task, day: DateComponents(year: 2027, month: 6, day: 15), on: app
            )
            let cutoff = try #require(task.cutoffAt)
            let exporter = try await FrozenTaskExportTests.exporter()
            let beforePath = try await FrozenTaskExportTests.capture(assignment.study, at: task.opensAt, app: app)
            let before = try await FrozenTaskExportTests.execute(beforePath, app: app, bearer: exporter)
            #expect(before.members.first { $0.bundleId == task.id }?.taskStatus == .ready)
            let opens = task.opensAt
            let receipt = try await Self.complete(task, cutoff: cutoff, early: early, on: app)
            #expect(receipt.acceptedAt == (early ? opens.addingTimeInterval(40) : cutoff.addingTimeInterval(3 * 86_400)))
            let download = try await app.sendRequest(.GET, before.path + "/download") { $0.bearerAuth(exporter) }
            #expect(download.status == .ok && Data(download.body.readableBytesView) == before.data)
            let afterPath = try await FrozenTaskExportTests.capture(assignment.study, at: receipt.acceptedAt, app: app)
            let after = try await FrozenTaskExportTests.execute(afterPath, app: app, bearer: exporter)
            let line = try FrozenStudyExportTests.task(try FrozenStudyExportTests.lines(after.data), id: task.id)
            let resource = try #require(line.resources.first)
            #expect(resource["status"]?.string == "completed" && line.resources.count == 2)
            // lastModified never precedes authoredOn, the assignment time.
            #expect(resource["lastModified"]?.string == (try TroveDateTranscoder().encode(max(receipt.acceptedAt, task.assignedAt))))
        }
    }
}
