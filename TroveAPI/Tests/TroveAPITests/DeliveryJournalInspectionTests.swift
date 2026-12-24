//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import Testing
@testable import TroveAPIClient


struct DeliveryJournalInspectionTests {
    @Test
    func walJournalIsRejectedWithoutCreatingSidecars() async throws {
        try await DeliveryFixture.withJournal { journal, url in
            await journal.close()
            let other = try DeliverySQLite(url: url)
            #expect(try other.query("PRAGMA journal_mode=WAL") { try DeliverySQLite.text($0, 0) } == ["wal"])
            other.close()
            let before = try Data(contentsOf: url)
            let parent = url.deletingLastPathComponent()
            let files = try FileManager.default.contentsOfDirectory(atPath: parent.path).sorted()
            #expect(throws: (any Error).self) { try EventDeliveryJournal(url: url, scope: DeliveryFixture.scope, mode: .openExisting) }
            #expect(try Data(contentsOf: url) == before)
            #expect(try FileManager.default.contentsOfDirectory(atPath: parent.path).sorted() == files)
        }
    }

    @Test
    func interruptedWriterIsRefusedWithoutRecoveringTheOriginal() async throws {
        try await DeliveryFixture.withJournal { journal, url in
            await journal.close()
            let writer = try DeliverySQLite(url: url)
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
