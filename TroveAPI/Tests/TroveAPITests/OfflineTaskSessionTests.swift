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
            let pending = try await DeliveryFixture.stage(journal, changes: ["queued-before-stop"])
            let scope = DeliveryFixture.scope
            let start = Date(timeIntervalSince1970: 1_800_000_000)
            let enrollment = UUID()
            let task = Self.assignment(enrollment: enrollment, at: start)
            let language = try #require(LanguageTag(rawValue: "de"))
            let session = try await journal.beginOfflineTaskSession(for: task, language: language, at: start, expectedScope: scope)
            await journal.close()
            let before = try Self.compactJournal(url)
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

    @Test(arguments: [21, 22])
    func unshippedFormatsAreRejectedWithoutChangingBytes(version: Int) async throws {
        try await DeliveryFixture.withJournal { journal, url in
            _ = try await DeliveryFixture.stage(journal, changes: ["queued-for-format-check"])
            await journal.close()
            let database = try DeliverySQLite(url: url)
            try database.execute("PRAGMA user_version = \(version)")
            database.close()
            let before = try Data(contentsOf: url)
            #expect(throws: DeliveryJournalError.unsupportedFormat) {
                try EventDeliveryJournal(url: url, scope: DeliveryFixture.scope, mode: .openExisting)
            }
            #expect(try Data(contentsOf: url) == before)
        }
    }

    @Test
    func oldJournalGainsSessionsWithoutLosingQueuedWork() async throws {
        try await DeliveryFixture.withJournal { journal, url in
            let pending = try await DeliveryFixture.stage(journal, changes: ["queued-before-sessions"])
            let stoppedEnrollment = UUID()
            let checkpoint = try await Self.makeVersion20(journal, at: url, stoppedEnrollment: stoppedEnrollment)
            let scope = DeliveryFixture.scope
            let before = try Data(contentsOf: url)
            let tooSmall = max(before.count, DeliveryJournalSchema.legacyMinimumDatabaseBytes)
            #expect(throws: DeliveryJournalError.capacityExceeded) {
                try EventDeliveryJournal(url: url, scope: scope, mode: .openExisting, limits: .init(maximumDatabaseBytes: tooSmall))
            }
            #expect(try Data(contentsOf: url) == before)
            // This cap is below the new-journal minimum but has room to upgrade this older file.
            let upgradeBudget = DeliveryJournalSchema.minimumDatabaseBytes - 4096
            let reopened = try EventDeliveryJournal(
                url: url, scope: scope, mode: .openExisting, limits: .init(maximumDatabaseBytes: upgradeBudget)
            )
            #expect(try await reopened.pendingDeliveryIDs() == pending)
            #expect(try await reopened.checkpoint(for: DeliveryFixture.sourceID) == checkpoint)
            #expect(try await reopened.collectionState().stoppedEnrollmentIDs == [stoppedEnrollment])
            let start = Date(timeIntervalSince1970: 1_800_000_000)
            let task = Self.assignment(enrollment: UUID(), at: start)
            let language = try #require(LanguageTag(rawValue: "de"))
            let session = try await reopened.beginOfflineTaskSession(for: task, language: language, at: start, expectedScope: scope)
            #expect(session.assignment == task)
            await reopened.close()
        }
    }
}


extension OfflineTaskSessionTests {
    private static func makeVersion20(
        _ journal: EventDeliveryJournal, at url: URL, stoppedEnrollment: UUID
    ) async throws -> EventDeliveryJournal.Checkpoint {
        let legacyRevision = UUID()
        let legacyContent = Data("""
            {"plans":[],"hasDiscoveredEnrollments":false,"stoppedEnrollmentIDs":["\(stoppedEnrollment.uuidString)"]}
            """.utf8)
        let legacy = try DeliverySQLite(url: url)
        defer { legacy.close() }
        try legacy.execute(
            "INSERT INTO collection_state(id, revision, content) VALUES (1, ?, ?)",
            [.text(legacyRevision.uuidString.lowercased()), .blob(legacyContent)]
        )
        let checkpoint = try await journal.checkpoint(for: DeliveryFixture.sourceID)
        #expect(checkpoint.collectionRevision == legacyRevision)
        await journal.close()
        try legacy.transaction {
            try DeliveryFixture.removeOmissionTables(from: legacy)
            try legacy.execute("DROP TABLE pending_consent")
            try legacy.execute("ALTER TABLE source_state DROP COLUMN inactive")
            try legacy.execute("DROP TABLE task_outcome_response")
            try legacy.execute("DROP TABLE task_outcome_outbox")
            try legacy.execute("DROP TABLE task_session")
            try legacy.execute("DROP TABLE collection_stop")
            try legacy.execute("PRAGMA user_version = 20")
        }
        try legacy.execute("VACUUM")
        return checkpoint
    }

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

    private static func compactJournal(_ url: URL) throws -> (bytes: Int, session: Data) {
        let database = try DeliverySQLite(url: url)
        defer { database.close() }
        try database.execute("VACUUM")
        #expect(try database.query("PRAGMA freelist_count") { sqlite3_column_int64($0, 0) } == [0])
        let session = try #require(database.query("SELECT content FROM task_session") { try DeliverySQLite.blob($0, 0) }.first)
        return (try Data(contentsOf: url).count, session)
    }
}
