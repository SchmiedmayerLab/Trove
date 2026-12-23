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


private actor ArtifactStorage: BufferedTestObjectStorageProvider {
    private var objects: [String: Data] = [:]
    private var beforeUpload: (@Sendable () async throws -> Void)?
    private(set) var deleted: [String] = []
    private var failDeletion = false

    func interceptUpload(_ action: @escaping @Sendable () async throws -> Void) { beforeUpload = action }
    func failDeletes(_ value: Bool) { failDeletion = value }
    func contains(_ key: String) -> Bool { objects[key] != nil }
    func keys(prefix: String) async throws -> [String] { objects.keys.filter { $0.hasPrefix(prefix) } }

    func uploadBuffered(data: Data, key: String, contentType: String) async throws {
        let action = beforeUpload
        beforeUpload = nil
        try await action?()
        objects[key] = data
    }

    func downloadBuffered(key: String, maximumBytes: Int) throws -> Data {
        guard let data = objects[key] else { throw ServerError.notFound("Synthetic artifact missing") }
        return data
    }

    func delete(key: String) throws {
        if failDeletion { throw ServerError.internalServerError("Synthetic deletion failure") }
        objects.removeValue(forKey: key)
        deleted.append(key)
    }

    func ensureBucketExists() {}
    func shutdown() {}
}


struct ArtifactLifecycleTests {
    private enum Rejected: Error { case transaction }
    private static let bytes = Data("%PDF-1.4 synthetic artifact".utf8)
    private static let owner = UUID()
    private static let scope = StudyArtifactScope(studyID: UUID())

    private static func discardEvents(on database: any Database) async throws -> Int {
        let sql = try #require(database as? any SQLDatabase)
        return try await sql.raw("SELECT count(*) AS count FROM audit_events").first()?.decode(column: "count", as: Int.self) ?? 0
    }

    @Test
    func acceptanceAndCleanupHaveDistinctDurableStates() async throws {
        let provider = ArtifactStorage()
        try await TestApp.withApp(storageProvider: provider) { app, _ in
            let store = ArtifactStore(database: app.db, storage: app.grove[ObjectStorageService.self])
            let reference = try await store.stage(Self.bytes, purpose: .consent, ownerID: Self.owner, scope: Self.scope)
            #expect(try await StoredArtifact.find(reference.id, on: app.db)?.state == .ready)
            await #expect(throws: (any Error).self) {
                try await store.download(id: reference.id, ownerID: Self.owner, purpose: .consent, expected: (reference.key, reference.digest))
            }
            try await app.db.transaction { transaction in try await store.retain(reference, on: transaction) }
            let report = try await store.cleanup(now: Date().addingTimeInterval(7200))
            #expect(report.deleted == 0)
            #expect(await provider.deleted.isEmpty)
            #expect(try await StoredArtifact.find(reference.id, on: app.db)?.state == .retained)
            let bytes = try await store.download(
                id: reference.id, ownerID: Self.owner, purpose: .consent, expected: (reference.key, reference.digest)
            )
            #expect(bytes == Self.bytes)
        }
    }

    /// Cleanup deletes the entries derived from the deleted bytes, unless another kept artifact holds the same bytes.
    @Test(arguments: [false, true])
    func cleanupDeletesDerivedEntriesWithTheLastSourceArtifact(shared: Bool) async throws {
        let provider = ArtifactStorage()
        try await TestApp.withApp(storageProvider: provider) { app, _ in
            let store = ArtifactStore(database: app.db, storage: app.grove[ObjectStorageService.self])
            let reference = try await store.stage(Self.bytes, purpose: .consent, ownerID: Self.owner, scope: Self.scope)
            if shared {
                let kept = try await store.stage(Self.bytes, purpose: .consent, ownerID: UUID(), scope: Self.scope)
                try await app.db.transaction { transaction in try await store.retain(kept, on: transaction) }
            }
            let cache = DerivedArtifactCache(storage: app.grove[ObjectStorageService.self])
            try await cache.store(Data("derived".utf8), source: reference.digest, kind: .questionnaire)
            #expect(try await !provider.keys(prefix: DerivedArtifactCache.prefix(source: reference.digest)).isEmpty)
            #expect(try await store.cleanup(now: Date().addingTimeInterval(7200)).deleted == 1)
            #expect(try await provider.keys(prefix: DerivedArtifactCache.prefix(source: reference.digest)).isEmpty == !shared)
        }
    }

    @Test
    func rollbackLeavesRecoverableUnacceptedStaging() async throws {
        let provider = ArtifactStorage()
        try await TestApp.withApp(storageProvider: provider) { app, _ in
            let store = ArtifactStore(database: app.db, storage: app.grove[ObjectStorageService.self])
            let reference = try await store.stage(Self.bytes, purpose: .consent, ownerID: Self.owner, scope: Self.scope)
            await #expect(throws: Rejected.transaction) {
                try await app.db.transaction { transaction in
                    try await store.retain(reference, on: transaction)
                    throw Rejected.transaction
                }
            }
            #expect(try await StoredArtifact.find(reference.id, on: app.db)?.state == .ready)
            let report = try await store.cleanup(now: Date().addingTimeInterval(7200))
            #expect(report.deleted == 1)
            #expect(await !provider.contains(reference.key))
            #expect(try await StoredArtifact.find(reference.id, on: app.db)?.state == .discarding)
        }
    }

    @Test
    func lateUploadCannotBeAcceptedAndIsDeletedOnTheNextSweep() async throws {
        let provider = ArtifactStorage()
        try await TestApp.withApp(storageProvider: provider) { app, _ in
            let store = ArtifactStore(database: app.db, storage: app.grove[ObjectStorageService.self])
            let started = Date()
            await provider.interceptUpload {
                let report = try await store.cleanup(now: started.addingTimeInterval(7200))
                #expect(report.deleted == 1)
            }
            await #expect(throws: (any Error).self) {
                try await store.stage(Self.bytes, purpose: .consent, ownerID: Self.owner, scope: Self.scope, now: started)
            }
            let record = try #require(try await StoredArtifact.query(on: app.db).first())
            let reference = try record.reference()
            #expect(record.state == .discarding)
            #expect(await provider.contains(reference.key))
            await #expect(throws: (any Error).self) {
                try await app.db.transaction { transaction in try await store.retain(reference, on: transaction) }
            }
            // The final deletion follows the first one after the delay and removes the late upload.
            #expect(try await store.cleanup(now: started.addingTimeInterval(14400)).deleted == 0)
            #expect(await provider.contains(reference.key))
            let report = try await store.cleanup(now: started.addingTimeInterval(7200 + ArtifactStore.finalCleanupDelay))
            #expect(report.deleted == 1)
            #expect(await !provider.contains(reference.key))
            #expect(try await StoredArtifact.query(on: app.db).count() == 1)
        }
    }

    @Test
    func deletionFailureKeepsItsRecoveryLocator() async throws {
        let provider = ArtifactStorage()
        try await TestApp.withApp(storageProvider: provider) { app, _ in
            let store = ArtifactStore(database: app.db, storage: app.grove[ObjectStorageService.self])
            let reference = try await store.stage(Self.bytes, purpose: .consent, ownerID: Self.owner, scope: Self.scope)
            let due = Date().addingTimeInterval(7200)
            await provider.failDeletes(true)
            let failed = try await store.cleanup(now: due)
            #expect(failed.failed == 1)
            #expect(failed.deleted == 0)
            #expect(await provider.contains(reference.key))
            await provider.failDeletes(false)
            // The failed claim becomes eligible again after an hour, not before.
            let early = try await store.cleanup(now: due.addingTimeInterval(1800))
            #expect((early.deleted, early.failed) == (0, 0))
            let retried = try await store.cleanup(now: due.addingTimeInterval(3600))
            #expect(retried.deleted == 1)
            #expect(await !provider.contains(reference.key))
            let deletedAt = try #require(try await StoredArtifact.find(reference.id, on: app.db)?.lastDeletedAt)
            #expect(abs(deletedAt.timeIntervalSince(due.addingTimeInterval(3600))) < 0.001)
        }
    }

    @Test
    func retriedDeletionIsAuditedOnce() async throws {
        let provider = ArtifactStorage()
        try await TestApp.withApp(storageProvider: provider) { app, _ in
            let store = ArtifactStore(database: app.db, storage: app.grove[ObjectStorageService.self])
            let reference = try await store.stage(Self.bytes, purpose: .consent, ownerID: Self.owner, scope: Self.scope)
            let due = Date().addingTimeInterval(7200)
            await provider.failDeletes(true)
            for hours in [0.0, 1, 2] {
                #expect(try await store.cleanup(now: due.addingTimeInterval(hours * 3600)).failed == 1)
            }
            await provider.failDeletes(false)
            #expect(try await store.cleanup(now: due.addingTimeInterval(3 * 3600)).deleted == 1)
            #expect(await !provider.contains(reference.key))
            #expect(try await Self.discardEvents(on: app.db) == 1)
        }
    }

    @Test
    func deletedArtifactIsDeletedOnceMoreAndThenLeavesTheQueue() async throws {
        let provider = ArtifactStorage()
        try await TestApp.withApp(storageProvider: provider) { app, _ in
            let store = ArtifactStore(database: app.db, storage: app.grove[ObjectStorageService.self])
            let reference = try await store.stage(Self.bytes, purpose: .consent, ownerID: Self.owner, scope: Self.scope)
            let due = Date().addingTimeInterval(7200)
            #expect(try await store.cleanup(now: due).deleted == 1)
            #expect(try await Self.discardEvents(on: app.db) == 1)
            // No later sweep claims it before the final deletion.
            for hours in [1.0, 2, 23] {
                #expect(try await store.cleanup(now: due.addingTimeInterval(hours * 3600)).deleted == 0)
            }
            let final = due.addingTimeInterval(ArtifactStore.finalCleanupDelay)
            #expect(try await store.cleanup(now: final).deleted == 1)
            #expect(await provider.deleted == [reference.key, reference.key])
            // The final deletion records no second audit event and removes the artifact from the queue.
            #expect(try await Self.discardEvents(on: app.db) == 1)
            let record = try #require(try await StoredArtifact.find(reference.id, on: app.db))
            #expect(record.state == .discarding)
            #expect(record.cleanupAfter == nil)
            #expect(abs(try #require(record.lastDeletedAt).timeIntervalSince(due)) < 0.001)
            for days in [2.0, 30, 365] {
                #expect(try await store.cleanup(now: due.addingTimeInterval(days * 86_400)).deleted == 0)
            }
            #expect(await provider.deleted.count == 2)
            #expect(try await Self.discardEvents(on: app.db) == 1)
        }
    }

    @Test
    func deletedArtifactsDoNotTakeTheBatchOfLaterOnes() async throws {
        let provider = ArtifactStorage()
        try await TestApp.withApp(storageProvider: provider) { app, _ in
            let store = ArtifactStore(database: app.db, storage: app.grove[ObjectStorageService.self])
            let started = Date()
            var earlier: [ArtifactReference] = []
            for _ in 0..<3 {
                earlier.append(try await store.stage(Self.bytes, purpose: .consent, ownerID: UUID(), scope: Self.scope, now: started))
            }
            let first = started.addingTimeInterval(7200)
            #expect(try await store.cleanup(limit: 3, now: first).deleted == 3)
            let final = first.addingTimeInterval(ArtifactStore.finalCleanupDelay)
            #expect(try await store.cleanup(limit: 3, now: final).deleted == 3)
            // Artifacts that expire later are each claimed by a batch of one, ahead of nothing that is done.
            let later = started.addingTimeInterval(2 * ArtifactStore.finalCleanupDelay)
            let pending = [
                try await store.stage(Self.bytes, purpose: .consent, ownerID: UUID(), scope: Self.scope, now: later),
                try await store.stage(Self.bytes, purpose: .consent, ownerID: UUID(), scope: Self.scope, now: later)
            ]
            let due = later.addingTimeInterval(7200)
            for _ in pending {
                let before = await provider.deleted.count
                #expect(try await store.cleanup(limit: 1, now: due).deleted == 1)
                let deleted = await provider.deleted
                #expect(deleted.count == before + 1)
                #expect(pending.map(\.key).contains(try #require(deleted.last)))
                #expect(!earlier.map(\.key).contains(try #require(deleted.last)))
            }
            #expect(try await store.cleanup(limit: 1, now: due).deleted == 0)
            #expect(try await Self.discardEvents(on: app.db) == 5)
        }
    }

    @Test
    func auditFailurePreventsCleanupAndItsFence() async throws {
        let provider = ArtifactStorage()
        try await TestApp.withApp(storageProvider: provider) { app, _ in
            let store = ArtifactStore(database: app.db, storage: app.grove[ObjectStorageService.self])
            let reference = try await store.stage(Self.bytes, purpose: .consent, ownerID: Self.owner, scope: Self.scope)
            try await TestDatabase.rejectAuditInserts(on: app.db)
            await #expect(throws: (any Error).self) { try await store.cleanup(now: Date().addingTimeInterval(7200)) }
            #expect(try await StoredArtifact.find(reference.id, on: app.db)?.state == .ready)
            #expect(await provider.deleted.isEmpty)
        }
    }

    @Test(arguments: [0, 101])
    func invalidBatchLimitDoesNotReachStorage(limit: Int) async throws {
        let provider = ArtifactStorage()
        try await TestApp.withApp(storageProvider: provider) { app, _ in
            let store = ArtifactStore(database: app.db, storage: app.grove[ObjectStorageService.self])
            await #expect(throws: (any Error).self) { try await store.cleanup(limit: limit) }
            #expect(await provider.deleted.isEmpty)
        }
    }
}
