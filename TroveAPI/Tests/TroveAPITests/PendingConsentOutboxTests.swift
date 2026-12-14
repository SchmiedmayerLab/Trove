//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import CTroveDeliverySQLite
import Foundation
import Testing
@testable import TroveAPIClient


struct PendingConsentOutboxTests {
    private let scope = DeliveryScope(backend: "https://trove.example.test", issuer: "https://id.example.test", subject: "synthetic")

    @Test
    func exactSignedCommandSurvivesReopenAndWrongAuthorityCannotReadOrClearIt() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("delivery.sqlite")
        let original = command()
        let enrollment = original.evidence.enrollmentID
        let initial = try EventDeliveryJournal(url: url, scope: scope, mode: .createNew)
        try await initial.stageConsent(original, expectedScope: scope)
        await initial.close()

        let reopened = try EventDeliveryJournal(url: url, scope: scope, mode: .openExisting)
        let wrongScopes = [
            DeliveryScope(backend: "https://other.example.test", issuer: scope.issuer, subject: scope.subject),
            DeliveryScope(backend: scope.backend, issuer: "https://other.example.test", subject: scope.subject),
            DeliveryScope(backend: scope.backend, issuer: scope.issuer, subject: "different")
        ]
        for wrong in wrongScopes {
            #expect(throws: DeliveryJournalError.wrongScope) {
                try EventDeliveryJournal(url: url, scope: wrong, mode: .openExisting)
            }
            await #expect(throws: DeliveryJournalError.wrongScope) {
                try await reopened.pendingConsent(for: enrollment, expectedScope: wrong)
            }
            await #expect(throws: DeliveryJournalError.wrongScope) {
                try await reopened.clearPendingConsent(enrollment: enrollment, commandID: original.evidence.commandID, expectedScope: wrong)
            }
        }
        #expect(try await reopened.pendingConsent(for: UUID(), expectedScope: scope) == nil)
        await #expect(throws: DeliveryJournalError.receiptConflict) {
            try await reopened.stageConsent(command(enrollment: enrollment), expectedScope: scope)
        }
        try await reopened.clearPendingConsent(enrollment: enrollment, commandID: UUID(), expectedScope: scope)
        #expect(try await reopened.pendingConsent(for: enrollment, expectedScope: scope) == original)
        try await reopened.clearPendingConsent(enrollment: enrollment, commandID: original.evidence.commandID, expectedScope: scope)
        #expect(try await reopened.pendingConsent(for: enrollment, expectedScope: scope) == nil)
        await reopened.close()
    }

    @Test
    func exceedingTheSharedByteBudgetLeavesNoPartialCommand() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("delivery.sqlite")
        let journal = try EventDeliveryJournal(url: url, scope: scope, mode: .createNew, limits: .init(maximumBytes: 2_048))
        let long = command(pdf: Data(repeating: 5, count: 2_048))
        await #expect(throws: DeliveryJournalError.capacityExceeded) {
            try await journal.stageConsent(long, expectedScope: scope)
        }
        #expect(try await journal.pendingConsentIdentity(for: long.evidence.enrollmentID, expectedScope: scope) == nil)
        let valid = command(enrollment: long.evidence.enrollmentID)
        try await journal.stageConsent(valid, expectedScope: scope)
        #expect(try await journal.pendingConsent(for: valid.evidence.enrollmentID, expectedScope: scope) == valid)
        await journal.close()
    }

    @Test(arguments: [24, 25, 26, 27])
    func upgradeRetainsQueuedDeliveriesTaskOutcomesAndSourceState(version: Int) async throws {
        try await DeliveryFixture.withJournal { journal, url in
            let deliveries = try await DeliveryFixture.stage(journal, changes: ["queued-before-consent-outbox"])
            let time = Date(timeIntervalSince1970: 1_823_000_000)
            let enrollment = UUID()
            let assignment = OfflineTaskSessionTests.assignment(enrollment: enrollment, at: time)
            let language = try #require(LanguageTag(rawValue: "en"))
            let session = try await journal.beginOfflineTaskSession(
                for: assignment, language: language, at: time, expectedScope: DeliveryFixture.scope
            )
            let outcome = try await journal.stageTaskOutcome(
                .failure(failedAt: time.addingTimeInterval(1)), for: session, idempotencyKey: UUID(), expectedScope: DeliveryFixture.scope
            )
            await journal.close()
            try seedPriorFormat(url, version: version)

            let reopened = try EventDeliveryJournal(url: url, scope: DeliveryFixture.scope, mode: .openExisting)
            #expect(try await reopened.pendingDeliveryIDs() == deliveries)
            #expect(try await reopened.pendingTaskOutcomes(expectedScope: DeliveryFixture.scope, enrollment: enrollment) == [outcome])
            let consent = command(enrollment: enrollment)
            try await reopened.stageConsent(consent, expectedScope: DeliveryFixture.scope)
            #expect(try await reopened.pendingConsent(for: enrollment, expectedScope: DeliveryFixture.scope) == consent)
            await reopened.close()

            let database = try DeliverySQLite(url: url)
            defer { database.close() }
            #expect(try database.query("PRAGMA user_version") { sqlite3_column_int64($0, 0) } == [28])
            #expect(try database.query("SELECT inactive FROM source_state") { sqlite3_column_int64($0, 0) } == [version == 24 ? 0 : 1])
        }
    }

    private func seedPriorFormat(_ url: URL, version: Int) throws {
        let legacy = try DeliverySQLite(url: url)
        defer { legacy.close() }
        try legacy.transaction {
            try legacy.execute("DROP TABLE pending_consent")
            if version < 27 { try legacy.execute("DROP TABLE legacy_omission_identity") }
            if version < 26 { try legacy.execute("DROP TABLE collection_omission") }
            if version < 25 { try legacy.execute("ALTER TABLE source_state DROP COLUMN inactive") }
            if version >= 25 { try legacy.execute("UPDATE source_state SET inactive = 1") }
            let formats = [
                24: "PRAGMA user_version = 24", 25: "PRAGMA user_version = 25",
                26: "PRAGMA user_version = 26", 27: "PRAGMA user_version = 27"
            ]
            try legacy.execute(try #require(formats[version]))
        }
    }

    private func command(enrollment: UUID = UUID(), pdf: Data = Data([0, 255, 82, 10])) -> PendingConsentCommand {
        .init(evidence: .init(
            enrollmentID: enrollment,
            commandID: UUID(),
            studyID: UUID(),
            studyTitle: "Synthetic study",
            reviewedRevision: 2,
            reviewedBundleSHA256: String(repeating: "a", count: 64),
            clientCapabilities: .init(definitionSchemaVersions: ["schema"], executionCapabilities: ["first", "second"]),
            presentation: .init(presentationId: UUID().uuidString, locale: "de-DE", digest: String(repeating: "b", count: 64)),
            enrollmentETag: "\"enrollment-\(enrollment.uuidString)-v1\"",
            expectedEnrollmentVersion: 1,
            responses: .init(selects: .init(additionalProperties: ["language": "Deutsch"]))
        ), pdf: pdf)
    }

    private func temporaryDirectory() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return root
    }
}
