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


struct SensorKitJournalMigrationTests {
    @Test(arguments: [17, 18])
    func additiveMigrationPreservesQueuedBytesAttemptsAndCursor(version: Int) async throws {
        try await DeliveryFixture.withJournal { journal, url in
            let ids = try await DeliveryFixture.stage(journal, changes: ["queued-before-replay"])
            let id = try #require(ids.first)
            let original = try #require(await journal.prepareAttempt(id))
            let checkpoint = try await journal.checkpoint(for: DeliveryFixture.sourceID)
            await journal.close()
            try makeLegacyJournal(url, version: version)
            let reopened = try EventDeliveryJournal(url: url, scope: DeliveryFixture.scope, mode: .openExisting)
            #expect(try await reopened.pendingDeliveryIDs() == ids)
            #expect(try await reopened.checkpoint(for: DeliveryFixture.sourceID) == checkpoint)
            let retry = try #require(await reopened.prepareAttempt(id))
            #expect(retry.bytes == original.bytes)
            #expect(retry.commitment.receiptLookup == original.commitment.receiptLookup)
            #expect(retry.custodyWasUncertain)
            await reopened.close()
            #expect(try schemaVersion(url) == DeliveryJournalSchema.version)
            let second = try EventDeliveryJournal(url: url, scope: DeliveryFixture.scope, mode: .openExisting)
            #expect(try await second.pendingDeliveryIDs() == ids)
            await second.close()
        }
    }

    @Test
    func wrongScopeCannotMigrateOrRewriteVersion17() async throws {
        try await DeliveryFixture.withJournal { journal, url in
            _ = try await DeliveryFixture.stage(journal, changes: ["retained"])
            await journal.close()
            try makeLegacyJournal(url, version: 17)
            let original = try Data(contentsOf: url)
            let wrong = DeliveryScope(backend: DeliveryFixture.scope.backend, issuer: DeliveryFixture.scope.issuer, subject: "other-account")
            #expect(throws: DeliveryJournalError.wrongScope) {
                try EventDeliveryJournal(url: url, scope: wrong, mode: .openExisting)
            }
            #expect(try Data(contentsOf: url) == original)
            #expect(try schemaVersion(url) == 17)
        }
    }

    @Test
    func logicalBudgetFailureRollsBackAllMigrationDDL() async throws {
        try await DeliveryFixture.withJournal { journal, url in
            let ids = try await DeliveryFixture.stage(journal, changes: ["retained"])
            await journal.close()
            try makeLegacyJournal(url, version: 17)
            let original = try Data(contentsOf: url)
            #expect(throws: DeliveryJournalError.capacityExceeded) {
                try EventDeliveryJournal(url: url, scope: DeliveryFixture.scope, mode: .openExisting, limits: .init(maximumBytes: 1))
            }
            #expect(try Data(contentsOf: url) == original)
            #expect(try schemaVersion(url) == 17)
            let inspection = try DeliverySQLite(url: url)
            #expect(try inspection.query("SELECT name FROM sqlite_master WHERE name LIKE 'sensorkit_%'", read: {
                try DeliverySQLite.text($0, 0)
            }).isEmpty)
            inspection.close()
            let reopened = try EventDeliveryJournal(url: url, scope: DeliveryFixture.scope, mode: .openExisting)
            #expect(try await reopened.pendingDeliveryIDs() == ids)
            await reopened.close()
        }
    }

    @Test
    func physicalBudgetFailurePreservesQueuedVersion17() async throws {
        try await DeliveryFixture.withJournal { journal, url in
            // The retained record is large enough that the format 17 file alone reaches the smallest accepted budget.
            let record = try RecordFixture.make(
                sourceID: DeliveryFixture.sourceID,
                registrationID: DeliveryFixture.epoch,
                seed: "retained",
                note: String(repeating: "x", count: 64 * 1024)
            )
            let targets = [EventTargetIntent.Target(consentID: DeliveryFixture.consentID, outputFullURLs: record.outputFullURLs)]
            let checkpoint = try await journal.checkpoint(for: DeliveryFixture.sourceID)
            let ids = try await journal.stage(from: checkpoint, nextCursor: Data([1]), payloads: [.init(bytes: record.json, targets: targets)])
            await journal.close()
            try makeLegacyJournal(url, version: 17)
            let database = try DeliverySQLite(url: url)
            try database.execute("VACUUM")
            let pages = try #require(database.query("PRAGMA page_count") { sqlite3_column_int64($0, 0) }.first)
            let pageSize = try #require(database.query("PRAGMA page_size") { sqlite3_column_int64($0, 0) }.first)
            database.close()
            let byteLimit = Int(pages * pageSize)
            try #require(byteLimit >= DeliveryJournalSchema.legacyMinimumDatabaseBytes)
            let original = try Data(contentsOf: url)
            #expect(throws: DeliveryJournalError.capacityExceeded) {
                try EventDeliveryJournal(
                    url: url, scope: DeliveryFixture.scope, mode: .openExisting, limits: .init(maximumDatabaseBytes: byteLimit)
                )
            }
            #expect(try Data(contentsOf: url) == original)
            #expect(try schemaVersion(url) == 17)
            let reopened = try EventDeliveryJournal(url: url, scope: DeliveryFixture.scope, mode: .openExisting)
            #expect(try await reopened.pendingDeliveryIDs() == ids)
            await reopened.close()
        }
    }

    private func makeLegacyJournal(_ url: URL, version: Int) throws {
        // Only removes the new, empty additive tables from this test's own disposable journal.
        let database = try DeliverySQLite(url: url)
        defer { database.close() }
        try database.transaction {
            try DeliveryFixture.removeOmissionTables(from: database)
            try database.execute("DROP TABLE pending_consent")
            try database.execute("ALTER TABLE source_state DROP COLUMN inactive")
            try database.execute("DROP TABLE task_outcome_response")
            try database.execute("DROP TABLE task_outcome_outbox")
            try database.execute("DROP TABLE task_session")
            try database.execute("DROP TABLE collection_stop")
            try database.execute("DROP TABLE native_collection_reconciliation")
            try database.execute("DROP TABLE sensorkit_recording_slice")
            if version == 17 {
                try database.execute("DROP TABLE sensorkit_batch_evidence")
            }
            try database.execute("PRAGMA user_version = \(version)")
        }
    }

    private func schemaVersion(_ url: URL) throws -> Int64 {
        let database = try DeliverySQLite(url: url)
        defer { database.close() }
        return try #require(database.query("PRAGMA user_version") { sqlite3_column_int64($0, 0) }.first)
    }
}
