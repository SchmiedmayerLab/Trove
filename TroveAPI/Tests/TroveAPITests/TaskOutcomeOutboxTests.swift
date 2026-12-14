// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import CTroveDeliverySQLite
import Foundation
import OpenAPIRuntime
import Testing
@testable import TroveAPIClient
import TroveAPITypes


struct TaskOutcomeOutboxTests {
    private static let scope = DeliveryFixture.scope
    private static let authored = "2027-01-15T08:00:00Z"
    // Spaces, field order and the trailing newline are part of the command identity.
    private static let bytes = Data("""
        { "subject": {"type":"Patient","identifier":{"system":"https://study.example.test","value":"synthetic"}},
          "authored": "\(authored)", "resourceType": "QuestionnaireResponse" }

        """.utf8)

    @Test
    func completionReplaysExactBytesAndRequiresMatchingReceipt() async throws {
        try await DeliveryFixture.withJournal { journal, url in
            let session = try await Self.start(journal)
            let key = UUID()
            let payload = TaskOutcomeCommand.Payload.completion(response: Self.bytes)
            let enrollment = try #require(UUID(uuidString: session.assignment.enrollmentId))
            #expect(try await journal.taskOutcomeStatus(id: session.assignment.id, enrollment: enrollment, expectedScope: Self.scope) == nil)
            let command = try await journal.stageTaskOutcome(payload, for: session, idempotencyKey: key, expectedScope: Self.scope)
            #expect(try await journal.stageTaskOutcome(payload, for: session, idempotencyKey: key, expectedScope: Self.scope) == command)
            await journal.close()

            let reopened = try EventDeliveryJournal(url: url, scope: Self.scope, mode: .openExisting)
            #expect(try await reopened.pendingTaskOutcomes(expectedScope: Self.scope) == [command])
            #expect(try await reopened.taskOutcomeStatus(id: command.taskID, enrollment: enrollment, expectedScope: Self.scope)
                == .pending(command))
            try await Self.expectAlteredCompletionConflicts(reopened, command: command)
            let confirmation = Self.confirm(session)
            _ = try await reopened.prepareTaskOutcome(command, expectedScope: Self.scope, confirmed: confirmation)
            await reopened.close()

            let retry = try EventDeliveryJournal(url: url, scope: Self.scope, mode: .openExisting)
            let request = try await retry.prepareTaskOutcome(command, expectedScope: Self.scope)
            guard case .completion(let input) = request, case .binary(let body) = input.body else {
                throw DeliveryJournalError.corruptJournal
            }
            #expect(try await Data(collecting: body, upTo: Self.bytes.count) == Self.bytes)
            #expect(input.path.taskId == command.taskID)
            #expect(input.headers.ifMatch == "\"\(session.id.uuidString.lowercased())\"")
            #expect(input.headers.idempotencyKey == key.uuidString.lowercased())

            let receipt = Self.completionReceipt(command, confirmation: confirmation)
            var altered = receipt
            altered.responseSHA256 = String(repeating: "0", count: 64)
            await #expect(throws: DeliveryJournalError.receiptConflict) {
                try await retry.acknowledgeTaskOutcome(.completion(altered), for: command, expectedScope: Self.scope)
            }
            #expect(try await retry.pendingTaskOutcomes(expectedScope: Self.scope) == [command])
            try await retry.acknowledgeTaskOutcome(.completion(receipt), for: command, expectedScope: Self.scope)
            await retry.close()

            try await Self.expectAcceptedOutcome(url: url, command: command, receipt: receipt)
        }
    }

    @Test
    func failureKeepsWireTimeAndConflictsWithOtherOutcomes() async throws {
        try await DeliveryFixture.withJournal { journal, _ in
            let session = try await Self.start(journal)
            let failedAt = Date(timeIntervalSinceReferenceDate: session.startedAt.timeIntervalSinceReferenceDate.rounded(.down))
            let key = UUID()
            let command = try await journal.stageTaskOutcome(
                .failure(failedAt: failedAt), for: session, idempotencyKey: key, expectedScope: Self.scope
            )
            let exact = try await journal.stageTaskOutcome(
                .failure(failedAt: failedAt.addingTimeInterval(0.0000001)), for: session, idempotencyKey: key, expectedScope: Self.scope
            )
            #expect(exact == command)
            await #expect(throws: DeliveryJournalError.taskOutcomeConflict) {
                try await journal.stageTaskOutcome(
                    .failure(failedAt: failedAt.addingTimeInterval(1)), for: session, idempotencyKey: key, expectedScope: Self.scope
                )
            }
            await #expect(throws: DeliveryJournalError.taskOutcomeConflict) {
                try await journal.stageTaskOutcome(
                    .completion(response: Self.bytes), for: session, idempotencyKey: key, expectedScope: Self.scope
                )
            }
            let request = try await journal.prepareTaskOutcome(command, expectedScope: Self.scope, confirmed: Self.confirm(session))
            guard case .failure(let input) = request, case .json(let body) = input.body else {
                throw DeliveryJournalError.corruptJournal
            }
            #expect(body.failedAt == failedAt)
            let receipt = Components.Schemas.TaskFailureReceipt(
                id: UUID().uuidString, taskId: command.taskID, sessionId: session.id.uuidString, version: 6, failedAt: failedAt
            )
            try await journal.acknowledgeTaskOutcome(.failure(receipt), for: command, expectedScope: Self.scope)
            #expect(try await journal.pendingTaskOutcomes(expectedScope: Self.scope).isEmpty)
        }
    }

    @Test
    func withdrawalHidesRetainedCommandAndOtherAccountsCannotReadOrSendIt() async throws {
        try await DeliveryFixture.withJournal { journal, url in
            let stopped = UUID()
            let session = try await Self.start(journal, enrollment: stopped)
            let active = try await Self.start(journal, id: String(repeating: "d", count: 64))
            let payload = TaskOutcomeCommand.Payload.completion(response: Self.bytes)
            let command = try await journal.stageTaskOutcome(payload, for: session, idempotencyKey: UUID(), expectedScope: Self.scope)
            let eligible = try await journal.stageTaskOutcome(payload, for: active, idempotencyKey: UUID(), expectedScope: Self.scope)
            let differentAccount = DeliveryScope(backend: Self.scope.backend, issuer: Self.scope.issuer, subject: "participant-b")
            await #expect(throws: DeliveryJournalError.wrongScope) {
                try await journal.pendingTaskOutcomes(expectedScope: differentAccount)
            }
            await #expect(throws: DeliveryJournalError.wrongScope) {
                try await journal.prepareTaskOutcome(command, expectedScope: differentAccount, confirmed: Self.confirm(session))
            }
            #expect(try await journal.pendingTaskOutcomes(expectedScope: Self.scope, limit: 1) == [command])
            try await Self.expectStatusRespectsScope(journal, active: eligible, stopped: command, otherScope: differentAccount)
            await journal.close()

            // Lower the logical cap beneath existing usage to prove a stop still commits.
            let bounded = try EventDeliveryJournal(url: url, scope: Self.scope, mode: .openExisting, limits: .init(maximumBytes: 1))
            _ = try await bounded.stopCollection(for: stopped)
            await bounded.close()

            let reopened = try EventDeliveryJournal(url: url, scope: Self.scope, mode: .openExisting)
            #expect(try await reopened.pendingTaskOutcomes(expectedScope: Self.scope, limit: 1) == [eligible])
            await #expect(throws: DeliveryJournalError.sourceRevoked) {
                try await reopened.taskOutcomeStatus(id: command.taskID, enrollment: stopped, expectedScope: Self.scope)
            }
            await #expect(throws: DeliveryJournalError.sourceRevoked) {
                try await reopened.prepareTaskOutcome(command, expectedScope: Self.scope, confirmed: Self.confirm(session))
            }
            await reopened.close()
            let inspection = try DeliverySQLite(url: url)
            defer { inspection.close() }
            #expect(try inspection.query("SELECT content FROM task_outcome_response WHERE task_id = ?", [.text(command.taskID)]) {
                try DeliverySQLite.blob($0, 0)
            } == [Self.bytes])
        }
    }

    @Test
    func completionEnforcesConfiguredPayloadLimitAtStage() async throws {
        try await DeliveryFixture.withJournal(limits: .init(maximumPayloadBytes: Self.bytes.count)) { journal, _ in
            let session = try await Self.start(journal)
            let key = UUID()
            await #expect(throws: DeliveryJournalError.capacityExceeded) {
                try await journal.stageTaskOutcome(
                    .completion(response: Self.bytes + Data([0x20])), for: session, idempotencyKey: key, expectedScope: Self.scope
                )
            }
            #expect(try await journal.pendingTaskOutcomes(expectedScope: Self.scope).isEmpty)
            let command = try await journal.stageTaskOutcome(
                .completion(response: Self.bytes), for: session, idempotencyKey: key, expectedScope: Self.scope
            )
            #expect(try await journal.pendingTaskOutcomes(expectedScope: Self.scope) == [command])
        }
    }

    @Test
    func largeResponsePreparesAndAcknowledgesAtPhysicalCapacity() async throws {
        try await DeliveryFixture.withJournal { journal, url in
            let session = try await Self.start(journal)
            let bytes = Self.bytes + Data(repeating: 0x20, count: 32_768)
            let command = try await journal.stageTaskOutcome(
                .completion(response: bytes), for: session, idempotencyKey: UUID(), expectedScope: Self.scope
            )
            let confirmation = Self.confirm(session)
            await journal.close()
            let inspection = try DeliverySQLite(url: url)
            try inspection.execute("VACUUM")
            #expect(try inspection.query("SELECT length(confirmation) FROM task_outcome_outbox") {
                sqlite3_column_int64($0, 0)
            } == [Int64(DeliveryJournalSchema.taskConfirmationBytes)])
            inspection.close()

            let bound = try Data(contentsOf: url).count
            let limited = try EventDeliveryJournal(
                url: url, scope: Self.scope, mode: .openExisting, limits: .init(maximumBytes: 1, maximumDatabaseBytes: bound)
            )
            _ = try await limited.prepareTaskOutcome(command, expectedScope: Self.scope, confirmed: confirmation)
            let replay = try await limited.prepareTaskOutcome(command, expectedScope: Self.scope)
            guard case .completion(let input) = replay, case .binary(let body) = input.body else {
                throw DeliveryJournalError.corruptJournal
            }
            #expect(try await Data(collecting: body, upTo: bytes.count) == bytes)
            var receipt = Self.completionReceipt(command, confirmation: confirmation)
            receipt.responseSHA256 = TaskOutcomeCommand.digest(bytes)
            try await limited.acknowledgeTaskOutcome(.completion(receipt), for: command, expectedScope: Self.scope)
            receipt.acceptedAt += 1
            await #expect(throws: DeliveryJournalError.receiptConflict) {
                try await limited.acknowledgeTaskOutcome(.completion(receipt), for: command, expectedScope: Self.scope)
            }
            #expect(try await limited.pendingTaskOutcomes(expectedScope: Self.scope).isEmpty)
            await limited.close()
            #expect(try Data(contentsOf: url).count == bound)
        }
    }

    @Test
    func format23RetainsSessionsAndQueuedEventsAndCapacityFailureRollsBack() async throws {
        try await DeliveryFixture.withJournal { journal, url in
            let session = try await Self.start(journal)
            let pending = try await DeliveryFixture.stage(journal, changes: ["queued-before-outbox"])
            let stopped = UUID()
            let state = try await journal.stopCollection(for: stopped)
            await journal.close()
            let legacy = try DeliverySQLite(url: url)
            try Self.removeNewCollectionSchema(from: legacy)
            try legacy.execute("DROP TABLE task_outcome_response")
            try legacy.execute("DROP TABLE task_outcome_outbox")
            try legacy.execute("PRAGMA user_version = 23")
            legacy.close()

            let reopened = try EventDeliveryJournal(url: url, scope: Self.scope, mode: .openExisting)
            #expect(try await reopened.pendingDeliveryIDs() == pending)
            let restored = try await reopened.collectionState()
            #expect(restored.stoppedEnrollmentIDs == [stopped])
            #expect(restored.revision == state.revision)
            let enrollment = try #require(UUID(uuidString: session.assignment.enrollmentId))
            #expect(try await reopened.offlineTaskSession(id: session.assignment.id, enrollment: enrollment, expectedScope: Self.scope) == session)
            await reopened.close()

            let bounded = try EventDeliveryJournal(url: url, scope: Self.scope, mode: .openExisting, limits: .init(maximumBytes: 1))
            await #expect(throws: DeliveryJournalError.capacityExceeded) {
                try await bounded.stageTaskOutcome(
                    .completion(response: Self.bytes), for: session, idempotencyKey: UUID(), expectedScope: Self.scope
                )
            }
            #expect(try await bounded.pendingTaskOutcomes(expectedScope: Self.scope).isEmpty)
            #expect(try await bounded.pendingDeliveryIDs() == pending)
            await bounded.close()
        }
    }

    @Test
    func format24PreservesPinnedResponseNativeRetryAndLocalStop() async throws {
        try await DeliveryFixture.withJournal { journal, url in
            let stopped = UUID()
            let session = try await Self.start(journal, enrollment: stopped)
            let command = try await journal.stageTaskOutcome(
                .completion(response: Self.bytes), for: session, idempotencyKey: UUID(), expectedScope: Self.scope
            )
            _ = try await journal.prepareTaskOutcome(command, expectedScope: Self.scope, confirmed: Self.confirm(session))
            let nativeID = try #require(await DeliveryFixture.stage(journal, changes: ["native-before-inactive-flag"]).first)
            let native = try #require(await journal.prepareAttempt(nativeID))
            _ = try await journal.stopCollection(for: stopped)
            let checkpoint = try await journal.checkpoint(for: DeliveryFixture.sourceID)
            let setup = try await journal.sourceSetup(for: DeliveryFixture.epoch)
            await journal.close()

            let legacy = try DeliverySQLite(url: url)
            try Self.removeNewCollectionSchema(from: legacy)
            try legacy.execute("PRAGMA user_version = 24")
            let retained = try Self.outboxBytes(legacy, taskID: command.taskID)
            legacy.close()

            let reopened = try EventDeliveryJournal(url: url, scope: Self.scope, mode: .openExisting)
            #expect(try await reopened.sourceSetup(for: setup.localID) == setup)
            #expect(try await reopened.checkpoint(for: DeliveryFixture.sourceID) == checkpoint)
            let retry = try #require(await reopened.prepareAttempt(nativeID))
            #expect(retry.bytes == native.bytes)
            #expect(retry.commitment.receiptLookup == native.commitment.receiptLookup)
            #expect(retry.custodyWasUncertain)
            #expect(try await reopened.collectionState().stoppedEnrollmentIDs == [stopped])
            #expect(try await reopened.pendingTaskOutcomes(expectedScope: Self.scope).isEmpty)
            await #expect(throws: DeliveryJournalError.sourceRevoked) {
                try await reopened.prepareTaskOutcome(command, expectedScope: Self.scope)
            }
            await reopened.close()

            let inspection = try DeliverySQLite(url: url)
            defer { inspection.close() }
            #expect(try inspection.query("PRAGMA user_version") { sqlite3_column_int64($0, 0) } == [DeliveryJournalSchema.version])
            #expect(try Self.outboxBytes(inspection, taskID: command.taskID) == retained)
            #expect(retained.first?.last == Self.bytes)
        }
    }
}


extension TaskOutcomeOutboxTests {
    private static func removeNewCollectionSchema(from database: DeliverySQLite) throws {
        try DeliveryFixture.removeOmissionTables(from: database)
        try database.execute("DROP TABLE pending_consent")
        try database.execute("ALTER TABLE source_state DROP COLUMN inactive")
    }

    private static func outboxBytes(_ database: DeliverySQLite, taskID: String) throws -> [[Data]] {
        try database.query("""
            SELECT command, confirmation, acknowledgement, task_outcome_response.content
            FROM task_outcome_outbox JOIN task_outcome_response USING (task_id) WHERE task_id = ?
            """, [.text(taskID)]) { statement in
            try (0...3).map { try DeliverySQLite.blob(statement, $0) }
        }
    }

    private static func expectAcceptedOutcome(
        url: URL, command: TaskOutcomeCommand, receipt: Components.Schemas.TaskCompletionReceipt
    ) async throws {
        let journal = try EventDeliveryJournal(url: url, scope: scope, mode: .openExisting)
        let enrollment = try #require(UUID(uuidString: command.session.assignment.enrollmentId))
        #expect(try await journal.pendingTaskOutcomes(expectedScope: scope).isEmpty)
        #expect(try await journal.taskOutcomeStatus(id: command.taskID, enrollment: enrollment, expectedScope: scope) == .accepted)
        try await journal.acknowledgeTaskOutcome(.completion(receipt), for: command, expectedScope: scope)
        #expect(try await journal.stageTaskOutcome(
            command.payload, for: command.session, idempotencyKey: command.idempotencyKey, expectedScope: scope
        ) == command)
        await journal.close()
    }

    private static func expectStatusRespectsScope(
        _ journal: EventDeliveryJournal, active: TaskOutcomeCommand, stopped: TaskOutcomeCommand, otherScope: DeliveryScope
    ) async throws {
        let activeEnrollment = try #require(UUID(uuidString: active.session.assignment.enrollmentId))
        let stoppedEnrollment = try #require(UUID(uuidString: stopped.session.assignment.enrollmentId))
        #expect(try await journal.recordedTaskOutcomeIDs(expectedScope: scope) == [active.taskID, stopped.taskID])
        #expect(try await journal.pendingTaskOutcomes(expectedScope: scope, excluding: [stopped.taskID], limit: 1) == [active])
        #expect(try await journal.pendingTaskOutcomes(expectedScope: scope, enrollment: stoppedEnrollment, limit: 1) == [stopped])
        #expect(try await journal.pendingTaskOutcomes(
            expectedScope: scope, enrollment: stoppedEnrollment, excluding: [stopped.taskID], limit: 1
        ).isEmpty)
        #expect(try await journal.taskOutcomeStatus(id: active.taskID, enrollment: activeEnrollment, expectedScope: scope) == .pending(active))
        await #expect(throws: DeliveryJournalError.wrongScope) {
            try await journal.taskOutcomeStatus(id: stopped.taskID, enrollment: stoppedEnrollment, expectedScope: otherScope)
        }
        await #expect(throws: DeliveryJournalError.unknownDelivery) {
            try await journal.taskOutcomeStatus(id: stopped.taskID, enrollment: activeEnrollment, expectedScope: scope)
        }
    }

    private static func expectAlteredCompletionConflicts(_ journal: EventDeliveryJournal, command: TaskOutcomeCommand) async throws {
        let key = command.idempotencyKey
        let payload = command.payload
        await #expect(throws: DeliveryJournalError.taskOutcomeConflict) {
            try await journal.stageTaskOutcome(
                .completion(response: bytes + Data([0x20])), for: command.session, idempotencyKey: key, expectedScope: scope
            )
        }
        await #expect(throws: DeliveryJournalError.taskOutcomeConflict) {
            try await journal.stageTaskOutcome(payload, for: command.session, idempotencyKey: UUID(), expectedScope: scope)
        }
        var confirmation = confirm(command.session)
        confirmation.id = UUID().uuidString
        await #expect(throws: DeliveryJournalError.taskOutcomeConflict) {
            try await journal.prepareTaskOutcome(command, expectedScope: scope, confirmed: confirmation)
        }
    }

    private static func start(
        _ journal: EventDeliveryJournal, enrollment: UUID = UUID(), id: String = String(repeating: "a", count: 64)
    ) async throws -> OfflineTaskSession {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        var task = OfflineTaskSessionTests.assignment(enrollment: enrollment, at: start)
        task.id = id
        let language = try #require(LanguageTag(rawValue: "de"))
        return try await journal.beginOfflineTaskSession(
            for: task, language: language, at: start.addingTimeInterval(0.5), expectedScope: scope
        )
    }

    private static func confirm(_ session: OfflineTaskSession) -> Components.Schemas.TaskSession {
        .init(
            id: session.id.uuidString,
            taskId: session.assignment.id,
            consentId: UUID().uuidString,
            language: session.language,
            startedAt: session.startedAt,
            performanceWindow: .init(start: session.assignment.opensAt, end: session.assignment.cutoffAt),
            subjectIdentifier: .init(system: "https://study.example.test", value: "synthetic")
        )
    }

    private static func completionReceipt(
        _ command: TaskOutcomeCommand, confirmation: Components.Schemas.TaskSession
    ) -> Components.Schemas.TaskCompletionReceipt {
        .init(
            id: UUID().uuidString,
            taskId: command.taskID,
            sessionId: confirmation.id,
            consentId: confirmation.consentId,
            revision: command.session.assignment.revision,
            questionnaireSHA256: command.session.assignment.sha256,
            responseSHA256: TaskOutcomeCommand.digest(bytes),
            language: confirmation.language,
            authored: authored,
            acceptedAt: command.session.startedAt.addingTimeInterval(600),
            performanceWindow: confirmation.performanceWindow,
            subjectIdentifier: confirmation.subjectIdentifier
        )
    }
}


extension TaskOutcomeOutboxTests {
    @Test(arguments: [
        "DELETE FROM collection_stop",
        "UPDATE collection_stop SET content = CAST(substr(content, 1, 37) || zeroblob(1) || substr(content, 39) AS BLOB)",
        "UPDATE task_session SET enrollment_id = '00000000-0000-4000-8000-000000000001'"
    ])
    func format23RejectsMissingHistoryOrConflictingSessionIntact(damage: String) async throws {
        try await DeliveryFixture.withJournal { journal, url in
            _ = try await Self.start(journal)
            _ = try await journal.stopCollection(for: UUID())
            await journal.close()
            let legacy = try DeliverySQLite(url: url)
            try Self.removeNewCollectionSchema(from: legacy)
            try legacy.execute("DROP TABLE task_outcome_response")
            try legacy.execute("DROP TABLE task_outcome_outbox")
            try legacy.execute("PRAGMA user_version = 23")
            try legacy.execute(damage)
            legacy.close()
            let before = try Data(contentsOf: url)
            #expect(throws: DeliveryJournalError.corruptJournal) {
                try EventDeliveryJournal(url: url, scope: Self.scope, mode: .openExisting)
            }
            #expect(try Data(contentsOf: url) == before)
        }
    }
}
