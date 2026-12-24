// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Crypto
import CTroveDeliverySQLite
import Foundation
import HTTPTypes
@_spi(Generated) import OpenAPIRuntime
import Testing
@testable import TroveAPIClient
import TroveAPITypes


struct OfflineTaskSessionTests {
    @Test
    func retainedSessionSurvivesReopenAndKeepsOriginalConfirmationEvidence() async throws {
        try await DeliveryFixture.withJournal { journal, url in
            let start = Date(timeIntervalSince1970: 1_800_000_000)
            let enrollment = UUID()
            let task = Self.assignment(enrollment: enrollment, at: start)
            let german = try #require(LanguageTag(rawValue: "de"))
            let english = try #require(LanguageTag(rawValue: "en"))
            let scope = DeliveryFixture.scope
            let session = try await journal.beginOfflineTaskSession(for: task, language: german, at: start, expectedScope: scope)
            let input = session.confirmation
            guard case .json(let command) = input.body else { throw DeliveryJournalError.corruptJournal }
            #expect(input.path.taskId == task.id)
            #expect(input.headers.ifMatch == "\"5\"")
            #expect(command.language == german)
            #expect(command.startedAt == start)
            #expect(UUID(uuidString: command.id) == session.id)

            await journal.close()
            let reopened = try EventDeliveryJournal(url: url, scope: scope, mode: .openExisting)
            #expect(try await reopened.offlineTaskSession(id: task.id, enrollment: enrollment, expectedScope: scope) == session)
            var refreshedAssignment = task
            refreshedAssignment.version += 1
            let retry = try await reopened.beginOfflineTaskSession(
                for: refreshedAssignment, language: english, at: start.addingTimeInterval(200), expectedScope: scope
            )
            #expect(retry == session)
            #expect(try await reopened.retainedTaskAssignments(enrollment: enrollment, expectedScope: scope) == [task])
            #expect(try await reopened.retainedTaskAssignments(enrollment: UUID(), expectedScope: scope).isEmpty)
            _ = try await reopened.stopCollection(for: enrollment)
            await #expect(throws: DeliveryJournalError.sourceRevoked) {
                try await reopened.offlineTaskSession(id: task.id, enrollment: enrollment, expectedScope: scope)
            }
            await #expect(throws: DeliveryJournalError.sourceRevoked) {
                try await reopened.retainedTaskAssignments(enrollment: enrollment, expectedScope: scope)
            }
            await reopened.close()
        }
    }

    @Test
    func stopAtBothStorageLimitsSurvivesReopenAndKeepsEvidence() async throws {
        try await DeliveryFixture.withJournal { journal, url in
            let pending = try await Self.stageLargeEvent(journal)
            let scope = DeliveryFixture.scope
            let start = Date(timeIntervalSince1970: 1_800_000_000)
            let enrollment = UUID()
            let task = Self.assignment(enrollment: enrollment, at: start)
            let language = try #require(LanguageTag(rawValue: "de"))
            let session = try await journal.beginOfflineTaskSession(for: task, language: language, at: start, expectedScope: scope)
            await journal.close()
            let before = try Self.compactJournal(url)
            try #require(before.bytes >= DeliveryJournalSchema.minimumDatabaseBytes)
            let limits = EventDeliveryJournal.Limits(maximumBytes: 1, maximumDatabaseBytes: before.bytes)
            let bounded = try EventDeliveryJournal(url: url, scope: scope, mode: .openExisting, limits: limits)
            #expect(try await bounded.offlineTaskSession(id: task.id, enrollment: enrollment, expectedScope: scope) == session)
            let stopped = try await bounded.stopCollection(for: enrollment)
            #expect(stopped.stoppedEnrollmentIDs == [enrollment])
            #expect(try await bounded.checkpoint(for: DeliveryFixture.sourceID).collectionRevision == stopped.revision)
            await bounded.close()

            let reopened = try EventDeliveryJournal(url: url, scope: scope, mode: .openExisting, limits: limits)
            await #expect(throws: DeliveryJournalError.sourceRevoked) {
                try await reopened.offlineTaskSession(id: task.id, enrollment: enrollment, expectedScope: scope)
            }
            var newAssignment = task
            newAssignment.id = String(repeating: "d", count: 64)
            await #expect(throws: DeliveryJournalError.sourceRevoked) {
                try await reopened.beginOfflineTaskSession(for: newAssignment, language: language, at: start, expectedScope: scope)
            }
            #expect(try await reopened.pendingDeliveryIDs() == pending)
            await reopened.close()
            #expect(try Data(contentsOf: url).count == before.bytes)
            let inspection = try DeliverySQLite(url: url)
            defer { inspection.close() }
            let retained = try #require(inspection.query("SELECT content FROM task_session") { try DeliverySQLite.blob($0, 0) }.first)
            #expect(retained == before.session)
            #expect(try JSONDecoder().decode(OfflineTaskSession.self, from: retained) == session)
        }
    }
}


extension OfflineTaskSessionTests {
    static func assignment(enrollment: UUID, at time: Date) -> Components.Schemas.ParticipantTaskOccurrence {
        .init(
            id: String(repeating: "a", count: 64),
            enrollmentId: enrollment.uuidString,
            publicationId: UUID().uuidString,
            revision: 1,
            artifactId: UUID().uuidString,
            bundleSha256: String(repeating: "b", count: 64),
            componentId: UUID().uuidString,
            scheduleId: UUID().uuidString,
            sha256: String(repeating: "c", count: 64),
            questionnaireCanonical: "https://study.example.test/Questionnaire/first|1",
            language: "en",
            administrationLanguages: ["en", "de"],
            opensAt: time,
            dueAt: time.addingTimeInterval(60),
            cutoffAt: time.addingTimeInterval(120),
            timeZone: "UTC",
            notification: false,
            state: .assigned,
            version: 5,
            assignedAt: time,
            resultReferences: []
        )
    }

    /// Keeps the compacted journal above the smallest accepted database budget.
    private static func stageLargeEvent(_ journal: EventDeliveryJournal) async throws -> [UUID] {
        let record = try RecordFixture.make(
            sourceID: DeliveryFixture.sourceID,
            registrationID: DeliveryFixture.epoch,
            seed: "queued-before-stop",
            note: String(repeating: "x", count: 64 * 1024)
        )
        let targets = [EventTargetIntent.Target(consentID: DeliveryFixture.consentID, outputFullURLs: record.outputFullURLs)]
        return try await journal.stage(
            from: journal.checkpoint(for: DeliveryFixture.sourceID), nextCursor: Data([1]), payloads: [.init(bytes: record.json, targets: targets)]
        )
    }

    private static func compactJournal(_ url: URL) throws -> (bytes: Int, session: Data) {
        let database = try DeliverySQLite(url: url)
        defer { database.close() }
        try database.execute("VACUUM")
        #expect(try database.query("PRAGMA freelist_count") { sqlite3_column_int64($0, 0) } == [0])
        let session = try #require(database.query("SELECT content FROM task_session") { try DeliverySQLite.blob($0, 0) }.first)
        return (try Data(contentsOf: url).count, session)
    }
}
