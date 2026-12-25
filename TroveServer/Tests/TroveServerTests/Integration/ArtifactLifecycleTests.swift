//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Fluent
import Foundation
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

    /// A client repeats a consent or a response after 503, but a publication candidate has to be validated again.
    @Test(arguments: [(ArtifactReference.Purpose.consent, 503), (.taskResponse, 503), (.publication, 409)])
    func anArtifactThatExpiredBeforeItsAcceptanceIsRefused(purpose: ArtifactReference.Purpose, status: Int) async throws {
        try await TestApp.withApp(storageProvider: ArtifactStorage()) { app, _ in
            let store = ArtifactStore(database: app.db, storage: app.grove[ObjectStorageService.self])
            let reference = try await store.stage(Self.bytes, purpose: purpose, ownerID: Self.owner, scope: Self.scope)
            #expect(try await store.cleanup(now: Date().addingTimeInterval(7200)).deleted == 1)
            let refusal = await #expect(throws: ServerError.self) {
                try await app.db.transaction { transaction in try await store.retain(reference, on: transaction) }
            }
            #expect(refusal.map { Int($0.status.code) } == status)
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
            let report = try await store.cleanup(now: started.addingTimeInterval(14400))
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
            let retried = try await store.cleanup(now: due.addingTimeInterval(7200))
            #expect(retried.deleted == 1)
            #expect(await !provider.contains(reference.key))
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
