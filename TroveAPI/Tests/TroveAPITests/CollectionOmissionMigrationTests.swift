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
import TroveAPITypes


struct CollectionOmissionMigrationTests {
    private typealias Fixture = CollectionOmissionDeliveryTests

    @Test
    func formatTwentySixPreservesTheAttemptedWireIDAndDerivesAnIDForUnattemptedRows() async throws {
        try await DeliveryFixture.withJournal { journal, url in
            let original = try Fixture.omission(value: "attempted")
            let unattempted = try Fixture.omission(value: "unattempted")
            try await Fixture.stage([original, unattempted], in: journal, cursor: Data([7]))
            let ids = try await journal.pendingOmissionIDs()
            let retry = Fixture.start.addingTimeInterval(60)
            try await journal.deferOmission(ids[0], until: retry)
            await journal.close()
            try Self.seedFormatTwentySix(url, attempted: [ids[0]])

            let reopened = try EventDeliveryJournal(url: url, scope: DeliveryFixture.scope, mode: .openExisting)
            #expect(try await reopened.pendingOmissionIDs() == ids)
            #expect(try await reopened.checkpoint(for: DeliveryFixture.sourceID).cursor == Data([7]))
            #expect(try await reopened.prepareOmissionAttempt(ids[0], at: Fixture.start) == nil)
            let first = try #require(await reopened.prepareOmissionAttempt(ids[0], at: retry))
            let second = try #require(await reopened.prepareOmissionAttempt(ids[1], at: retry))
            #expect(first.queueID == ids[0] && first.submissionID == ids[0] && first.attemptCount == 2)
            #expect(first.submission == original.submission(id: ids[0]))
            #expect(second.queueID == ids[1] && second.attemptCount == 1)
            #expect(try second.submissionID == unattempted.submissionID(sourceID: DeliveryFixture.sourceID))
            #expect(second.submissionID != second.queueID)
            await reopened.close()
            #expect(try Fixture.schemaVersion(url) == DeliveryJournalSchema.version)
        }
    }

    @Test
    func formatTwentySixKeepsEachAttemptedWireIDForIdenticalEvidence() async throws {
        try await DeliveryFixture.withJournal { journal, url in
            let original = try Fixture.omission()
            let second = try Fixture.omission(consents: [UUID()])
            let expanded = try Fixture.omission(consents: original.consentIDs + second.consentIDs)
            try await Fixture.stage([original, second, expanded], in: journal, cursor: Data([1]))
            let ids = try await journal.pendingOmissionIDs()
            let legacyIDs = Array(ids.prefix(2))
            await journal.close()
            try Self.seedFormatTwentySix(url, attempted: legacyIDs)

            let upgraded = try EventDeliveryJournal(url: url, scope: DeliveryFixture.scope, mode: .openExisting)
            for id in legacyIDs {
                #expect(try await upgraded.prepareOmissionAttempt(id, at: Fixture.start)?.submissionID == id)
            }
            let newAttempt = try #require(await upgraded.prepareOmissionAttempt(ids[2], at: Fixture.start))
            #expect(try newAttempt.submissionID == expanded.submissionID(sourceID: DeliveryFixture.sourceID))
            #expect(newAttempt.submissionID != newAttempt.queueID)
            #expect(newAttempt.submissionID.uuid.6 >> 4 == 8)
            await upgraded.close()
        }
    }

    @Test
    func expandedTargetsRecoverWhenOnlyOneOfSeveralLocalLegacyAliasesWasRetained() async throws {
        try await DeliveryFixture.withJournal { journal, url in
            let original = try Fixture.omission()
            let sibling = try Fixture.omission(consents: [UUID()])
            let expanded = try Fixture.omission(consents: original.consentIDs + sibling.consentIDs)
            try await Fixture.stage([original, sibling, expanded], in: journal, cursor: Data([1]))
            let ids = try await journal.pendingOmissionIDs()
            for id in ids.prefix(2) {
                try await journal.deferOmission(id, until: Fixture.start.addingTimeInterval(60))
            }
            await journal.close()
            try Self.seedFormatTwentySix(url, attempted: Array(ids.prefix(2)))

            let source = DeliveryFixture.sourceID
            let canonical = try expanded.submissionID(sourceID: source).uuidString.lowercased()
            // Only the higher alias reached the server. The earlier client guessed the lower one.
            let stored = try #require(ids.prefix(2).map { $0.uuidString.lowercased() }.max())
            let transport = Fixture.OmissionTransport(behavior: .respond { member in
                guard member.omissionId == canonical || member.omissionId == stored else {
                    return .refused(.init(title: "Omission Rejected", status: 409))
                }
                // The server echoes the submitted ID even when retaining new targets on its existing v4 row.
                return .retained(.init(
                    omissionId: member.omissionId,
                    sourceId: source.uuidString.lowercased(),
                    receivedAt: Fixture.start,
                    retainedConsentIds: member.consentIds,
                    closedConsentIds: []
                ))
            })
            let upgraded = try EventDeliveryJournal(url: url, scope: DeliveryFixture.scope, mode: .openExisting)
            _ = try await Fixture.drainer(upgraded, transport: transport).drain()
            #expect(await transport.submissions.flatMap(\.omissions).map(\.omissionId) == [canonical])
            #expect(try await upgraded.pendingOmissionIDs() == Array(ids.prefix(2)))
            #expect(try await upgraded.omissionStatus(for: ids[2]) == .reported)
            await upgraded.close()
        }
    }

    @Test(arguments: [23, 26, 27])
    func upgradeRecoversACommittedReceiptAndAddsLaterTargetsUnderTheSameWireID(version: Int) async throws {
        try await DeliveryFixture.withJournal { journal, url in
            let original = try Fixture.omission()
            let added = UUID()
            let later = UUID()
            let expanded = try Fixture.omission(consents: [DeliveryFixture.consentID, added])
            let reconciled = try Fixture.omission(consents: [DeliveryFixture.consentID, added, later])
            try await Fixture.stage([original], in: journal, cursor: Data([1]))
            let queueID = try #require(await journal.pendingOmissionIDs().first)
            await journal.close()
            try Self.seedAttemptedOmission(url, original: original, id: queueID, version: version)
            let before = try Self.omissionBytes(url)

            let transport = Fixture.OmissionTransport(behavior: .retain(losesResponse: true))
            let committed = try await Self.commitLegacySubmission(original, queueID: queueID, transport: transport)
            let wireID = queueID.uuidString.lowercased()
            await transport.configure(.retain(losesResponse: false))

            let upgraded = try EventDeliveryJournal(url: url, scope: DeliveryFixture.scope, mode: .openExisting)
            #expect(try Self.omissionBytes(url) == before)
            try await Fixture.stage([expanded], in: upgraded, cursor: Data([2]))
            _ = try await Fixture.drainer(upgraded, transport: transport).drain()
            #expect(try await upgraded.pendingOmissionIDs().isEmpty)
            await upgraded.close()

            let reopened = try EventDeliveryJournal(url: url, scope: DeliveryFixture.scope, mode: .openExisting)
            try await Fixture.stage([reconciled], in: reopened, cursor: Data([3]))
            _ = try await Fixture.drainer(reopened, transport: transport).drain()
            #expect(try await reopened.pendingOmissionIDs().isEmpty)
            await reopened.close()

            let submissions = await transport.submissions.flatMap(\.omissions)
            #expect(submissions == [
                original.submission(id: queueID), original.submission(id: queueID),
                expanded.submission(id: queueID), reconciled.submission(id: queueID)
            ])
            var expandedReceipt = committed
            expandedReceipt.retainedConsentIds = reconciled.submission(id: queueID).consentIds
            #expect(await transport.receipts == [wireID: expandedReceipt])
            #expect(await transport.retainedTargets == [wireID: Set(reconciled.consentIDs.map { $0.uuidString.lowercased() })])
        }
    }

    @Test
    func omissionFormatTwentyThreePreservesQueueOrderAndLegacyStops() async throws {
        try await DeliveryFixture.withJournal { journal, url in
            let first = try Fixture.omission(value: "first")
            let second = try Fixture.omission(value: "second")
            let deliveries = try await DeliveryFixture.stage(journal, changes: ["legacy-event"])
            try await Fixture.stage([first, second], in: journal, cursor: Data([7]))
            let ids = try await journal.pendingOmissionIDs()
            let stopped = UUID()
            let revision = UUID()
            let retry = Fixture.start.addingTimeInterval(60)
            try await journal.deferOmission(ids[0], until: retry)
            await journal.close()
            try Self.seedAttemptedOmission(url, original: first, id: ids[0], version: 23)
            try Self.seedLegacyStop(url, enrollment: stopped, revision: revision)
            try Self.checkFailedOmissionFormatUpgrades(url)
            let scope = DeliveryFixture.scope
            let omissionBefore = try Self.omissionBytes(url)
            let upgraded = try EventDeliveryJournal(url: url, scope: scope, mode: .openExisting)
            #expect(try Self.omissionBytes(url) == omissionBefore)
            #expect(try await upgraded.pendingOmissionIDs() == ids)
            #expect(try await upgraded.pendingDeliveryIDs() == deliveries)
            let checkpoint = try await upgraded.checkpoint(for: DeliveryFixture.sourceID)
            #expect(checkpoint.cursor == Data([7]))
            #expect(checkpoint.collectionRevision == revision)
            #expect(try await upgraded.collectionState().stoppedEnrollmentIDs == [stopped])
            #expect(try await upgraded.prepareOmissionAttempt(ids[0], at: Fixture.start) == nil)
            let attempted = try #require(await upgraded.prepareOmissionAttempt(ids[0], at: retry))
            #expect(attempted.submissionID == ids[0] && attempted.attemptCount == 2)
            let unattempted = try #require(await upgraded.prepareOmissionAttempt(ids[1], at: retry))
            #expect(try unattempted.submissionID == second.submissionID(sourceID: DeliveryFixture.sourceID))
            await upgraded.close()
            #expect(try Fixture.schemaVersion(url) == DeliveryJournalSchema.version)
        }
    }

    @Test(arguments: ["CREATE TABLE task_session (content BLOB) STRICT", "CREATE INDEX extra ON collection_omission (id)"])
    func unrecognizedFormatTwentyThreeFailsWithFileIntact(extraSchema: String) async throws {
        try await DeliveryFixture.withJournal { journal, url in
            let original = try Fixture.omission()
            try await Fixture.stage([original], in: journal, cursor: Data([7]))
            let id = try #require(await journal.pendingOmissionIDs().first)
            await journal.close()
            try Self.seedAttemptedOmission(url, original: original, id: id, version: 23)
            do {
                let database = try DeliverySQLite(url: url)
                defer { database.close() }
                try database.execute(extraSchema)
            }
            let before = try Data(contentsOf: url)
            #expect(throws: DeliveryJournalError.unsupportedFormat) {
                try EventDeliveryJournal(url: url, scope: DeliveryFixture.scope, mode: .openExisting)
            }
            #expect(try Data(contentsOf: url) == before)
        }
    }
}


extension CollectionOmissionMigrationTests {
    private static func seedLegacyStop(_ url: URL, enrollment: UUID, revision: UUID) throws {
        let collection = Data("""
            {"plans":[],"hasDiscoveredEnrollments":false,"stoppedEnrollmentIDs":["\(enrollment.uuidString)"]}
            """.utf8)
        let database = try DeliverySQLite(url: url)
        defer { database.close() }
        try database.execute("INSERT INTO collection_state(id, revision, content) VALUES (1, ?, ?)", [
            .text(revision.uuidString.lowercased()), .blob(collection)
        ])
        try database.execute("VACUUM")
    }

    private static func checkFailedOmissionFormatUpgrades(_ url: URL) throws {
        let before = try Data(contentsOf: url)
        let scope = DeliveryFixture.scope
        let wrongScope = DeliveryScope(backend: scope.backend, issuer: scope.issuer, subject: scope.subject + "-other")
        #expect(throws: DeliveryJournalError.wrongScope) {
            try EventDeliveryJournal(url: url, scope: wrongScope, mode: .openExisting)
        }
        let cap = max(before.count, DeliveryJournalSchema.legacyMinimumDatabaseBytes)
        #expect(throws: DeliveryJournalError.capacityExceeded) {
            try EventDeliveryJournal(url: url, scope: scope, mode: .openExisting, limits: .init(maximumDatabaseBytes: cap))
        }
        #expect(try Data(contentsOf: url) == before)
    }

    private static func commitLegacySubmission(
        _ original: CollectionOmission, queueID: UUID, transport: Fixture.OmissionTransport
    ) async throws -> Components.Schemas.CollectionOmissionReceipt {
        let client = try Fixture.client(transport)
        let wireID = queueID.uuidString.lowercased()
        let installation = DeliveryFixture.epoch.uuidString.lowercased()
        await #expect(throws: (any Error).self) {
            _ = try await client.submitParticipantOmissions(.init(
                path: .init(sourceId: DeliveryFixture.sourceID.uuidString.lowercased()),
                headers: .init(troveSourceInstallationID: installation, troveSourceCredential: Data("synthetic".utf8).base64EncodedString()),
                body: .json(.init(omissions: [original.submission(id: queueID)]))
            ))
        }
        let committed = try #require(await transport.receipts[wireID])
        #expect(await transport.retainedTargets[wireID] == Set(original.consentIDs.map { $0.uuidString.lowercased() }))
        return committed
    }

    private static func omissionBytes(_ url: URL) throws -> [Data] {
        let database = try DeliverySQLite(url: url)
        defer { database.close() }
        return try database.query("SELECT content FROM collection_omission ORDER BY rowid") { try DeliverySQLite.blob($0, 0) }
    }

    private static func seedAttemptedOmission(
        _ url: URL, original: CollectionOmission, id: UUID, version: Int
    ) throws {
        if version != 27 {
            try seedBeforeAliases(url, attempted: [id], version: version)
            return
        }
        let database = try DeliverySQLite(url: url)
        defer { database.close() }
        let evidenceID = try original.submissionID(sourceID: DeliveryFixture.sourceID)
        try database.transaction {
            try database.execute("DROP TABLE pending_consent")
            try database.execute("UPDATE collection_omission SET attempt_count = 1 WHERE id = ?", [.text(id.uuidString.lowercased())])
            try database.execute(
                "INSERT INTO legacy_omission_identity (evidence_id, submission_id) VALUES (?, ?)",
                [.text(evidenceID.uuidString.lowercased()), .text(id.uuidString.lowercased())]
            )
            try database.execute("PRAGMA user_version = 27")
        }
    }

    private static func seedFormatTwentySix(_ url: URL, attempted: [UUID]) throws {
        try seedBeforeAliases(url, attempted: attempted, version: 26)
    }

    private static func seedBeforeAliases(_ url: URL, attempted: [UUID], version: Int) throws {
        let database = try DeliverySQLite(url: url)
        defer { database.close() }
        try database.transaction {
            try database.execute("DROP TABLE pending_consent")
            try database.execute("DROP TABLE legacy_omission_identity")
            for id in attempted {
                try database.execute("UPDATE collection_omission SET attempt_count = 1 WHERE id = ?", [.text(id.uuidString.lowercased())])
            }
            if version == 23 {
                // The omission-only schema from the lower lineage lacks all these participant additions.
                try database.execute("DROP TABLE task_outcome_response")
                try database.execute("DROP TABLE task_outcome_outbox")
                try database.execute("DROP TABLE task_session")
                try database.execute("DROP TABLE collection_stop")
                try database.execute("ALTER TABLE source_state DROP COLUMN inactive")
            }
            try database.execute("PRAGMA user_version = \(version)")
        }
    }
}


extension CollectionOmissionMigrationTests {
    @Test
    func format23FencesLegacyHandleBeforeFirstAttemptOrNewInsertion() async throws {
        try await DeliveryFixture.withJournal { journal, url in
            let original = try Fixture.omission()
            try await Fixture.stage([original], in: journal, cursor: Data([1]))
            let id = try #require(await journal.pendingOmissionIDs().first)
            await journal.close()
            try Self.seedBeforeAliases(url, attempted: [], version: 23)
            let legacy = try DeliverySQLite(url: url)
            defer { legacy.close() }
            #expect(try legacy.query("PRAGMA user_version") { sqlite3_column_int($0, 0) } == [23])

            let upgraded = try EventDeliveryJournal(url: url, scope: DeliveryFixture.scope, mode: .openExisting)
            // The historical writer must commit its increment before any network request.
            #expect(throws: DeliverySQLite.Failure.self) {
                try legacy.execute(
                    "UPDATE collection_omission SET attempt_count = min(attempt_count + 1, 1000000) WHERE id = ?",
                    [.text(id.uuidString.lowercased())]
                )
            }
            #expect(throws: DeliverySQLite.Failure.self) {
                try legacy.transaction {
                    try legacy.execute("UPDATE acquisition_query SET cursor = x'ff'")
                    try legacy.execute("""
                        INSERT INTO collection_omission(id, source_id, content, content_sha256)
                        SELECT ?, source_id, content, ? FROM collection_omission WHERE id = ?
                        """, [.text(UUID().uuidString.lowercased()), .text(String(repeating: "a", count: 64)), .text(id.uuidString.lowercased())])
                }
            }
            #expect(try await upgraded.checkpoint(for: DeliveryFixture.sourceID).cursor == Data([1]))
            let retry = try #require(await upgraded.prepareOmissionAttempt(id))
            #expect(retry.attemptCount == 1)
            #expect(try retry.submissionID == original.submissionID(sourceID: DeliveryFixture.sourceID))
            let expanded = try Fixture.omission(consents: original.consentIDs + [UUID()])
            try await Fixture.stage([expanded], in: upgraded, cursor: Data([2]))
            let newID = try #require(await upgraded.pendingOmissionIDs().last)
            let fresh = try #require(await upgraded.prepareOmissionAttempt(newID))
            #expect(try fresh.submissionID == expanded.submissionID(sourceID: DeliveryFixture.sourceID))
            await upgraded.close()
        }
    }

    @Test
    func format23LegacyReaderCannotCollectAfterANewStop() async throws {
        try await DeliveryFixture.withJournal { journal, url in
            await journal.close()
            try Self.seedBeforeAliases(url, attempted: [], version: 23)
            let legacy = try DeliverySQLite(url: url)
            defer { legacy.close() }
            let select = "SELECT revision, content FROM collection_state WHERE id = 1"
            try legacy.execute(select)
            let upgraded = try EventDeliveryJournal(url: url, scope: DeliveryFixture.scope, mode: .openExisting)
            let stopped = UUID()
            let state = try await upgraded.stopCollection(for: stopped)
            let discovery = try ParticipantCollectionSnapshot(plans: [], enrollmentIDs: [])
            _ = try await upgraded.retainCollectionSnapshot(discovery, replacing: state)
            #expect(throws: DeliverySQLite.Failure.self) { try legacy.execute(select) }
            #expect(throws: DeliverySQLite.Failure.self) {
                try legacy.transaction {
                    try legacy.execute("UPDATE acquisition_query SET cursor = x'ff'")
                    try legacy.execute("SELECT (SELECT revision FROM collection_state WHERE id = 1) FROM acquisition_query")
                }
            }
            #expect(try await upgraded.checkpoint(for: DeliveryFixture.sourceID).cursor == nil)
            await upgraded.close()
            let reopened = try EventDeliveryJournal(url: url, scope: DeliveryFixture.scope, mode: .openExisting)
            let restored = try await reopened.collectionState()
            #expect(restored.isStopped(stopped) && restored.snapshot != nil)
            await reopened.close()
        }
    }

    @Test(arguments: [
        "UPDATE collection_omission SET source_id = '00000000-0000-4000-8000-000000000001'",
        "UPDATE source_state SET binding = x'7b7d'",
        "UPDATE acquisition_query SET checkpoint_revision = 'xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx' WHERE id <> local_id",
        "UPDATE acquisition_query SET id = 'xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx' WHERE id <> local_id",
        "UPDATE delivery SET id = 'invalid-delivery-id'",
        "UPDATE collection_omission SET content_sha256 = lower(hex(zeroblob(32)))"
    ])
    func format23RejectsAmbiguousOmissionInputIntact(damage: String) async throws {
        try await DeliveryFixture.withJournal { journal, url in
            _ = try await journal.createQuery(for: DeliveryFixture.sourceID, queryID: UUID(), definition: Data([3]))
            _ = try await DeliveryFixture.stage(journal, changes: ["retained-event"])
            try await Fixture.stage([Fixture.omission()], in: journal, cursor: Data([1]))
            await journal.close()
            try Self.seedBeforeAliases(url, attempted: [], version: 23)
            let legacy = try DeliverySQLite(url: url)
            try legacy.execute(damage)
            legacy.close()
            let before = try Data(contentsOf: url)
            #expect(throws: DeliveryJournalError.corruptJournal) {
                try EventDeliveryJournal(url: url, scope: DeliveryFixture.scope, mode: .openExisting)
            }
            #expect(try Data(contentsOf: url) == before)
        }
    }

    @Test
    func format23RejectsWALWithoutCreatingSidecars() async throws {
        try await DeliveryFixture.withJournal { journal, url in
            await journal.close()
            try Self.seedBeforeAliases(url, attempted: [], version: 23)
            let old = try DeliverySQLite(url: url)
            #expect(try old.query("PRAGMA journal_mode=WAL") { try DeliverySQLite.text($0, 0) } == ["wal"])
            old.close()
            let before = try Data(contentsOf: url)
            let parent = url.deletingLastPathComponent()
            let files = try FileManager.default.contentsOfDirectory(atPath: parent.path).sorted()
            #expect(throws: (any Error).self) { try EventDeliveryJournal(url: url, scope: DeliveryFixture.scope, mode: .openExisting) }
            #expect(try Data(contentsOf: url) == before)
            #expect(try FileManager.default.contentsOfDirectory(atPath: parent.path).sorted() == files)
        }
    }

    @Test
    func format23KeepsSeparateSourceBindingsAndRequestIDs() async throws {
        try await DeliveryFixture.withJournal { journal, url in
            let sources = [DeliveryFixture.sourceID, UUID()]
            try await DeliveryFixture.register(journal, sourceID: sources[1], query: Data([7]))
            let original = try Fixture.omission()
            for source in sources {
                _ = try await journal.stage(
                    from: journal.checkpoint(for: source), nextCursor: Data([1]), payloads: [], recordingDeclarations: [], omissions: [original]
                )
            }
            let setups = try await journal.sourceSetups()
            let ids = try await journal.pendingOmissionIDs()
            await journal.close()
            try Self.seedBeforeAliases(url, attempted: ids, version: 23)
            let upgraded = try EventDeliveryJournal(url: url, scope: DeliveryFixture.scope, mode: .openExisting)
            #expect(try await upgraded.sourceSetups() == setups)
            for (source, id) in zip(sources, ids) {
                let attempt = try #require(await upgraded.prepareOmissionAttempt(id))
                #expect(attempt.sourceID == source && attempt.submissionID == id && attempt.omission == original)
            }
            await upgraded.close()
        }
    }

    @Test(arguments: [false, true])
    func format23RefusesInterruptedWriterWithoutRecoveringOriginal(mixedSchema: Bool) async throws {
        try await DeliveryFixture.withJournal { journal, url in
            await journal.close()
            try Self.seedBeforeAliases(url, attempted: [], version: 23)
            let writer = try DeliverySQLite(url: url)
            if mixedSchema { try writer.execute("CREATE TABLE task_session (content BLOB) STRICT") }
            let committed = try Data(contentsOf: url)
            try writer.execute("PRAGMA cache_size = 3")
            try writer.execute("PRAGMA cache_spill = ON")
            try writer.execute("BEGIN IMMEDIATE")
            try writer.execute("INSERT INTO collection_state VALUES (1, ?, zeroblob(2000000))", [.text(UUID().uuidString)])
            // Capture a spilled writer while paused, including its hot DELETE-mode rollback journal.
            let copy = url.deletingLastPathComponent().appendingPathComponent("interrupted.sqlite")
            let sidecar = URL(fileURLWithPath: copy.path + "-journal")
            try FileManager.default.copyItem(at: url, to: copy)
            try FileManager.default.copyItem(atPath: url.path + "-journal", toPath: sidecar.path)
            try writer.execute("ROLLBACK")
            writer.close()
            let before = try Data(contentsOf: copy)
            let recovery = try Data(contentsOf: sidecar)
            #expect(before != committed)
            #expect(recovery.prefix(8) == Data([0xd9, 0xd5, 0x05, 0xf9, 0x20, 0xa1, 0x63, 0xd7]))
            let scope = DeliveryFixture.scope
            let other = DeliveryScope(backend: scope.backend, issuer: scope.issuer, subject: scope.subject + "-other")
            for account in [other, scope] {
                #expect(throws: (any Error).self) { try EventDeliveryJournal(url: copy, scope: account, mode: .openExisting) }
                #expect(try Data(contentsOf: copy) == before)
                #expect(try Data(contentsOf: sidecar) == recovery)
            }
        }
    }
}
