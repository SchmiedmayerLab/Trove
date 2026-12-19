//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Fluent
import Foundation
import SQLKit
import Testing
@testable import TroveServer


extension DatabaseRuntimePrivilegesTests {
    /// The cleanup login's column grants suffice to claim, delete twice and then retire an artifact from the queue.
    @Test
    func cleanupLoginRetiresDeletedArtifacts() async throws {
        try await Self.withRuntime(mode: .cleanup) { fixture in
            try await DatabaseRuntimePrivileges.validate(on: fixture.database, mode: .cleanup)
            let storage = fixture.operatorApp.grove[ObjectStorageService.self]
            let staged = try await ArtifactStore(database: fixture.operatorDatabase, storage: storage)
                .stage(Data("%PDF-1.4 synthetic".utf8), purpose: .consent, ownerID: UUID(), scope: .init(studyID: UUID()))
            let store = ArtifactStore(database: fixture.database, storage: storage)
            let due = Date().addingTimeInterval(7200)
            let final = due.addingTimeInterval(ArtifactStore.finalCleanupDelay)
            for (now, deleted) in [(due, 1), (due.addingTimeInterval(3600), 0), (final, 1), (final.addingTimeInterval(86_400), 0)] {
                let report = try await store.cleanup(now: now)
                #expect((report.deleted, report.failed) == (deleted, 0))
            }
            let record = try #require(try await StoredArtifact.find(staged.id, on: fixture.operatorDatabase))
            #expect(record.state == .discarding)
            #expect(record.cleanupAfter == nil)
            #expect(record.lastDeletedAt != nil)
            let events = try await fixture.admin.raw("SELECT count(*) AS count FROM audit_events WHERE target_id = \(bind: staged.id)")
                .first()
            #expect(try events?.decode(column: "count", as: Int.self) == 1)
        }
    }
}
