// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Crypto
import Foundation
import OpenAPIRuntime
import SotoS3
import Testing
@testable import TroveServer


actor ArchiveTestStorage: ObjectStorageProvider {
    typealias VersionReader = RecoveryExportVersionReader
    typealias VersionInventory = StudyExportRecoveryClosure.VersionInventory

    enum Failure: Error {
        case invalidPUT
        case missingObject
        case uncertainPUT
        case deleteFailed
        case segmentDenied
        case ambiguousObject
    }

    static let recoveryTarget = VersionReader.Target(bucket: "trove-export-recovery-fixture", expectedOwner: "111122223333")

    private var objects: [String: Data] = [:]
    private(set) var recoveryInventory: [VersionInventory] = []
    private var uncertainKey: String?
    private var cancelReadKey: String?
    private var ambiguousReadKey: String?
    private var readDelay: Duration?
    private var deleteFails = false
    private var authorizedSegments = 0
    private(set) var downloads: [String] = []

    var lengths: [String: Int] { objects.mapValues(\.count) }

    var evidence: [StudyExportArchiveStorage.ObjectEvidence] {
        objects.map { key, bytes in
            StudyExportArchiveStorage.ObjectEvidence(
                key: key, byteCount: bytes.count, sha256: SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            )
        }
        .sorted { $0.key < $1.key }
    }

    /// Select immutable synthetic versions at publication, independently of any later recovered database read.
    func selectRecoveryArchive(studyID: UUID, scope: StudyExportArchiveStorage.Scope, storedScope: StudyExportArchiveStorage.Scope) {
        let selected = objects.filter { $0.key.hasPrefix(storedScope.prefix + "/") }.sorted { $0.key < $1.key }
        let observations = selected.map { key, bytes -> VersionReader.Observation in
            .init(
                target: Self.recoveryTarget,
                logicalKey: key,
                key: "artifacts/" + key,
                versionID: UUID().uuidString.lowercased(),
                lastModified: Date(timeIntervalSince1970: 1_700_000_000),
                byteCount: bytes.count,
                sha256: Data(SHA256.hash(data: bytes)),
                contentType: StudyExportArchiveStorage.contentType,
                metadata: [:]
            )
        }
        recoveryInventory.append(.init(studyID: studyID, scope: scope, objects: observations))
    }

    /// Simulate an exact GetObject against the selected fixture version, never a current-version lookup.
    func fetchRecoveryVersion(_ request: S3.GetObjectRequest) async throws -> S3.GetObjectOutput {
        let matches = recoveryInventory.flatMap(\.objects).filter {
            $0.key == request.key && $0.versionID == request.versionId && $0.target.bucket == request.bucket
                && $0.target.expectedOwner == request.expectedBucketOwner
        }
        guard matches.count == 1, let row = matches.first, request.range == nil, request.partNumber == nil else {
            throw VersionReader.Failure.identityMismatch
        }
        let body = try await downloadBody(key: row.logicalKey)
        let bytes = try await Data(collecting: body, upTo: row.byteCount)
        return .init(
            body: .init(bytes: bytes),
            contentLength: Int64(row.byteCount),
            contentType: row.contentType,
            lastModified: row.lastModified,
            metadata: row.metadata,
            versionId: row.versionID
        )
    }

    func upload(body: HTTPBody, key: String, contentType: String) async throws {
        guard case .known(let length) = body.length, let count = Int(exactly: length),
              count > 0, contentType == "application/octet-stream", objects[key] == nil else {
            throw Failure.invalidPUT
        }
        let data = try await Data(collecting: body, upTo: count)
        guard data.count == count else { throw Failure.invalidPUT }
        objects[key] = data
        if key == uncertainKey { throw Failure.uncertainPUT }
    }

    func downloadBody(key: String) async throws -> HTTPBody {
        downloads.append(key)
        if let readDelay { try await ContinuousClock().sleep(for: readDelay) }
        if key == ambiguousReadKey { throw Failure.ambiguousObject }
        guard let bytes = objects[key] else { throw Failure.missingObject }
        if key == cancelReadKey {
            withUnsafeCurrentTask { $0?.cancel() }
        }
        // A false or absent storage length must never bypass the per-object running limit.
        return HTTPBody(bytes, length: .unknown)
    }

    func delete(key: String) async throws {
        if deleteFails {
            deleteFails = false
            throw Failure.deleteFailed
        }
        objects[key] = nil
    }

    func keys(prefix: String) async throws -> [String] { objects.keys.filter { $0.hasPrefix(prefix) }.sorted() }

    func ensureBucketExists() async throws {}

    func shutdown() async throws {}

    func replace(_ key: String, with bytes: Data?) { objects[key] = bytes }

    func corrupt(_ key: String) throws {
        guard var bytes = objects[key] else { throw Failure.missingObject }
        bytes[bytes.startIndex] ^= 1
        objects[key] = bytes
    }

    func failAfterPUT(_ key: String) { uncertainKey = key }

    func cancelOnGET(_ key: String) { cancelReadKey = key }

    func ambiguousOnGET(_ key: String) { ambiguousReadKey = key }

    func delayReads(by delay: Duration) { readDelay = delay }

    func failNextDelete() { deleteFails = true }

    func authorizeFirstSegment() throws {
        guard authorizedSegments == 0 else { throw Failure.segmentDenied }
        authorizedSegments += 1
    }
}


struct StudyExportArchiveRecoveryTests {
    private typealias Format = StudyExportArchiveStorage

    @Test(arguments: [0, 1, 2, 5, 8, 11, 17])
    func evidenceContainsEveryRequiredObjectExactlyOnce(byteCount: Int) async throws {
        let provider = ArchiveTestStorage()
        let storage = ObjectStorageService(provider: provider)
        let sink = try StudyExportArchiveSink(storage: storage, jobID: UUID(), segmentSize: 2)
        try await sink.write(Data((0..<byteCount).map { UInt8($0) }))
        let descriptor = try await sink.finish()
        let sibling = try StudyExportArchiveSink(storage: storage, jobID: descriptor.scope.jobID, segmentSize: 2)
        try await sibling.write(Data("unrelated".utf8))
        _ = try await sibling.finish()
        let expected = await provider.evidence.filter { $0.key.hasPrefix(descriptor.scope.prefix + "/") }
        let storedBytes = UInt64(expected.reduce(0) { $0 + $1.byteCount })
        let evidence = try await descriptor.recoveryEvidence(
            from: storage, maximumObjects: expected.count, maximumStoredBytes: storedBytes
        )
        #expect(evidence == expected)
        let downloads = await provider.downloads
        #expect(downloads.sorted() == expected.map(\.key))
        #expect(Set(downloads).count == downloads.count)
    }

    @Test
    func budgetRejectsMetadataBytesAndObjectCountBeforeReading() async throws {
        let provider = ArchiveTestStorage()
        let storage = ObjectStorageService(provider: provider)
        let sink = try StudyExportArchiveSink(storage: storage, jobID: UUID(), segmentSize: 2)
        try await sink.write(Data("abcde".utf8))
        let descriptor = try await sink.finish()
        // Three segments, one proof, one roots object with two digests.
        let requiredBytes = UInt64(5 + 4 * Format.digestSize)
        await #expect(throws: Format.Failure.recoveryBudgetExceeded) {
            _ = try await descriptor.recoveryEvidence(from: storage, maximumObjects: 4, maximumStoredBytes: requiredBytes)
        }
        await #expect(throws: Format.Failure.recoveryBudgetExceeded) {
            _ = try await descriptor.recoveryEvidence(from: storage, maximumObjects: 5, maximumStoredBytes: requiredBytes - 1)
        }
        #expect(await provider.downloads.isEmpty)
        #expect(try await descriptor.recoveryEvidence(from: storage, maximumObjects: 5, maximumStoredBytes: requiredBytes).count == 5)
    }

    @Test(arguments: [UInt64.max, UInt64(1) << 60])
    func overflowCannotAuthorizeTraversal(byteCount: UInt64) async throws {
        let provider = ArchiveTestStorage()
        let descriptor = Format.Descriptor(
            scope: .init(jobID: UUID(), attemptID: UUID()),
            byteCount: byteCount,
            segmentSize: 1,
            rootsSHA256: Data(repeating: 0, count: Format.digestSize),
            contentSHA256: String(repeating: "0", count: 64)
        )
        await #expect(throws: Format.Failure.recoveryBudgetExceeded) {
            _ = try await descriptor.recoveryEvidence(
                from: ObjectStorageService(provider: provider), maximumObjects: .max, maximumStoredBytes: .max
            )
        }
        #expect(await provider.downloads.isEmpty)
    }

    @Test(arguments: ["roots", "proofs/1/0", "segments/2"], ["missing", "tampered", "oversized", "truncated"])
    func missingOrTamperedObjectsCannotReturnEvidence(path: String, alteration: String) async throws {
        let provider = ArchiveTestStorage()
        let storage = ObjectStorageService(provider: provider)
        let sink = try StudyExportArchiveSink(storage: storage, jobID: UUID(), segmentSize: 2)
        try await sink.write(Data("abcde".utf8))
        let descriptor = try await sink.finish()
        let key = descriptor.scope.prefix + "/" + path
        let length = try #require(await provider.lengths[key])
        switch alteration {
        case "missing": await provider.replace(key, with: nil)
        case "tampered": try await provider.corrupt(key)
        case "oversized": await provider.replace(key, with: Data(repeating: 0, count: length + 1))
        case "truncated": await provider.replace(key, with: Data(repeating: 0, count: length - 1))
        default: Issue.record("Unknown synthetic alteration")
        }
        await #expect(throws: (any Error).self) {
            _ = try await descriptor.recoveryEvidence(from: storage, maximumObjects: 10, maximumStoredBytes: 1024)
        }
    }

    @Test
    func ambiguousReadbackRefusesArchive() async throws {
        let provider = ArchiveTestStorage()
        let storage = ObjectStorageService(provider: provider)
        let sink = try StudyExportArchiveSink(storage: storage, jobID: UUID(), segmentSize: 2)
        try await sink.write(Data("abcde".utf8))
        let descriptor = try await sink.finish()
        await provider.ambiguousOnGET(descriptor.scope.segmentKey(2))
        await #expect(throws: ArchiveTestStorage.Failure.ambiguousObject) {
            _ = try await descriptor.recoveryEvidence(from: storage, maximumObjects: 10, maximumStoredBytes: 1024)
        }
    }

    @Test(arguments: ["", "abcde"])
    func wholeContentDigestIsRequiredEvenForEmptyArchive(content: String) async throws {
        let provider = ArchiveTestStorage()
        let storage = ObjectStorageService(provider: provider)
        let sink = try StudyExportArchiveSink(storage: storage, jobID: UUID(), segmentSize: 2)
        try await sink.write(Data(content.utf8))
        let original = try await sink.finish()
        let descriptor = Format.Descriptor(
            scope: original.scope,
            byteCount: original.byteCount,
            segmentSize: original.segmentSize,
            rootsSHA256: original.rootsSHA256,
            contentSHA256: String(repeating: "0", count: 64)
        )
        await #expect(throws: Format.Failure.integrityMismatch) {
            _ = try await descriptor.recoveryEvidence(from: storage, maximumObjects: 10, maximumStoredBytes: 1024)
        }
        let expectedKeys = await provider.evidence.map(\.key)
        #expect(await provider.downloads.sorted() == expectedKeys)
    }

    @Test
    func cancellationCannotReturnPartialEvidence() async throws {
        let provider = ArchiveTestStorage()
        let storage = ObjectStorageService(provider: provider)
        let sink = try StudyExportArchiveSink(storage: storage, jobID: UUID(), segmentSize: 2)
        try await sink.write(Data("abcdef".utf8))
        let descriptor = try await sink.finish()
        await provider.cancelOnGET(descriptor.scope.segmentKey(1))
        let task = Task {
            try await descriptor.recoveryEvidence(from: storage, maximumObjects: 10, maximumStoredBytes: 1024)
        }
        await #expect(throws: CancellationError.self) { _ = try await task.value }
        #expect(await provider.downloads.last == descriptor.scope.segmentKey(1))
    }
}


struct StudyExportArchiveStorageTests {
    @Test(arguments: [2, 3, 511, 512])
    func writerRoundTripsThroughKnownLengthObjects(segmentSize: Int) async throws {
        let provider = ArchiveTestStorage()
        let storage = ObjectStorageService(provider: provider)
        let sink = try StudyExportArchiveSink(storage: storage, jobID: UUID(), segmentSize: segmentSize)
        var expected = Data()
        var writer = StudyExportArchiveWriter { chunk in
            expected.append(chunk)
            try await sink.write(chunk)
        }
        let codebook = Data("{}".utf8)
        _ = try await writer.append(.codebook, byteCount: UInt64(codebook.count), read: source(codebook))
        let receipt = try await writer.finish(manifestByteCount: 2, readManifest: source(codebook))
        let descriptor = try await sink.finish()
        let body = try descriptor.download(from: storage)
        #expect(descriptor.byteCount == receipt.byteCount)
        #expect(descriptor.contentSHA256 == receipt.sha256)
        #expect(body.length == .known(Int64(receipt.byteCount)))
        #expect(body.iterationBehavior == .single)
        var iterator = body.makeAsyncIterator()
        #expect(await provider.downloads.isEmpty)
        #expect(try await iterator.next() == ArraySlice(expected.prefix(segmentSize)))
        let scope = descriptor.scope
        let firstReads = await provider.downloads
        #expect(firstReads.first == scope.rootsKey)
        #expect(firstReads.last == scope.segmentKey(0))
        #expect(firstReads.filter { $0.hasPrefix(scope.prefix + "/segments/") } == [scope.segmentKey(0)])

        var actual = Data(expected.prefix(segmentSize))
        while let chunk = try await iterator.next() {
            actual.append(contentsOf: chunk)
        }
        #expect(actual == expected)
        #expect(try await iterator.next() == nil)
        let objectLengths = await provider.lengths
        let segmentLengths = objectLengths.filter { $0.key.hasPrefix(scope.prefix + "/segments/") }
        let count = (expected.count - 1) / segmentSize + 1
        #expect(segmentLengths.count == count)
        for index in 0..<count {
            #expect(segmentLengths[scope.segmentKey(UInt64(index))] == min(segmentSize, expected.count - index * segmentSize))
        }
    }

    @Test
    func persistedDescriptorRejectsSameLengthWithADifferentChecksum() async throws {
        let storage = ObjectStorageService(provider: ArchiveTestStorage())
        let attempt = UUID()
        let sink = try StudyExportArchiveSink(storage: storage, jobID: UUID(), attemptID: attempt, segmentSize: 2)
        let content = Data("ABCD".utf8)
        try await sink.write(content)
        let original = try await sink.finish()
        let descriptor = try JSONDecoder().decode(StudyExportArchiveStorage.Descriptor.self, from: JSONEncoder().encode(original))
        #expect(descriptor.scope.attemptID == attempt)
        let matching = SHA256.hash(data: content).map { String(format: "%02x", $0) }.joined()
        let different = SHA256.hash(data: Data("ABCE".utf8)).map { String(format: "%02x", $0) }.joined()
        try descriptor.requireContent(byteCount: 4, sha256: matching)
        #expect(throws: StudyExportArchiveStorage.Failure.integrityMismatch) {
            try descriptor.requireContent(byteCount: 4, sha256: different)
        }
    }

    @Test(arguments: ["", "abcd"])
    func downloadWithholdsFinalSegmentWhenContentChecksumDiffers(content: String) async throws {
        let storage = ObjectStorageService(provider: ArchiveTestStorage())
        let sink = try StudyExportArchiveSink(storage: storage, jobID: UUID(), segmentSize: 2)
        try await sink.write(Data(content.utf8))
        let original = try await sink.finish()
        let descriptor = StudyExportArchiveStorage.Descriptor(
            scope: original.scope,
            byteCount: original.byteCount,
            segmentSize: original.segmentSize,
            rootsSHA256: original.rootsSHA256,
            contentSHA256: String(repeating: "0", count: 64)
        )

        if content.isEmpty {
            #expect(try await Data(collecting: original.download(from: storage), upTo: 1).isEmpty)
            #expect(throws: StudyExportArchiveStorage.Failure.integrityMismatch) {
                _ = try descriptor.download(from: storage)
            }
        } else {
            var iterator = try descriptor.download(from: storage).makeAsyncIterator()
            #expect(try await iterator.next() == ArraySlice("ab".utf8))
            await #expect(throws: StudyExportArchiveStorage.Failure.integrityMismatch) { try await iterator.next() }
            #expect(try await iterator.next() == nil)
        }
    }

    @Test(arguments: [Data("XY".utf8), Data("X".utf8), Data("XYZ".utf8), nil])
    func damagedSegmentIsWithheld(replacement: Data?) async throws {
        let provider = ArchiveTestStorage()
        let storage = ObjectStorageService(provider: provider)
        let sink = try StudyExportArchiveSink(storage: storage, jobID: UUID(), segmentSize: 2)
        try await sink.write(Data("abcdefghijk".utf8))
        let descriptor = try await sink.finish()
        await provider.replace(descriptor.scope.segmentKey(1), with: replacement)
        var iterator = try descriptor.download(from: storage).makeAsyncIterator()
        #expect(try await iterator.next() == ArraySlice("ab".utf8))
        await #expect(throws: (any Error).self) { try await iterator.next() }
        #expect(try await iterator.next() == nil)
        #expect(await provider.downloads.last == descriptor.scope.segmentKey(1))
    }

    @Test(arguments: [true, false])
    func modifiedDigestEvidenceIsWithheld(changeRoots: Bool) async throws {
        let provider = ArchiveTestStorage()
        let storage = ObjectStorageService(provider: provider)
        let sink = try StudyExportArchiveSink(storage: storage, jobID: UUID(), segmentSize: 2)
        try await sink.write(Data("abcd".utf8))
        let descriptor = try await sink.finish()
        let key = changeRoots ? descriptor.scope.rootsKey : descriptor.scope.proofKey(level: 1, index: 0)
        try await provider.corrupt(key)
        var iterator = try descriptor.download(from: storage).makeAsyncIterator()
        await #expect(throws: StudyExportArchiveStorage.Failure.integrityMismatch) { try await iterator.next() }
        #expect(try await iterator.next() == nil)
        #expect(await provider.downloads == (changeRoots ? [key] : [descriptor.scope.rootsKey, key]))
    }

    @Test
    func deniedSegmentIsWithheldAndStopsFurtherReads() async throws {
        let provider = ArchiveTestStorage()
        let storage = ObjectStorageService(provider: provider)
        let sink = try StudyExportArchiveSink(storage: storage, jobID: UUID(), segmentSize: 2)
        try await sink.write(Data("abcdef".utf8))
        let descriptor = try await sink.finish()
        let body = try descriptor.download(from: storage) { try await provider.authorizeFirstSegment() }
        var iterator = body.makeAsyncIterator()
        #expect(try await iterator.next() == ArraySlice("ab".utf8))
        await #expect(throws: ArchiveTestStorage.Failure.segmentDenied) { try await iterator.next() }
        #expect(try await iterator.next() == nil)
        let scope = descriptor.scope
        let reads = await provider.downloads.filter { $0.hasPrefix(scope.prefix + "/segments/") }
        #expect(reads == [scope.segmentKey(0), scope.segmentKey(1)])
    }

    @Test
    func cancelledReadDoesNotAdvanceToAnotherSegment() async throws {
        let provider = ArchiveTestStorage()
        let storage = ObjectStorageService(provider: provider)
        let sink = try StudyExportArchiveSink(storage: storage, jobID: UUID(), segmentSize: 2)
        try await sink.write(Data("abcd".utf8))
        let descriptor = try await sink.finish()
        await provider.cancelOnGET(descriptor.scope.segmentKey(0))
        let task = Task {
            var iterator = try descriptor.download(from: storage).makeAsyncIterator()
            return try await iterator.next()
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(await provider.downloads.last == descriptor.scope.segmentKey(0))
    }

    @Test(arguments: ["segments/1", "proofs/1/0", "roots"])
    func cleanupCoversUncertainPUTAndPreservesSibling(failurePath: String) async throws {
        let provider = ArchiveTestStorage()
        let storage = ObjectStorageService(provider: provider)
        let jobID = UUID()
        let sibling = try StudyExportArchiveSink(storage: storage, jobID: jobID, segmentSize: 2)
        try await sibling.write(Data("safe".utf8))
        let ready = try await sibling.finish()
        let siblingKeys = try await provider.keys(prefix: ready.scope.prefix + "/")

        let sink = try StudyExportArchiveSink(storage: storage, jobID: jobID, segmentSize: 2)
        let prefix = sink.scope.prefix + "/"
        await provider.failAfterPUT(prefix + failurePath)
        await #expect(throws: ArchiveTestStorage.Failure.uncertainPUT) {
            try await sink.write(Data("partial".utf8))
            _ = try await sink.finish()
        }
        #expect(try await provider.keys(prefix: prefix).contains(prefix + failurePath))
        await #expect(throws: StudyExportArchiveStorage.Failure.invalidState) { _ = try await sink.finish() }

        await provider.failNextDelete()
        await #expect(throws: ArchiveTestStorage.Failure.deleteFailed) { try await sink.discardUnreferencedAttempt() }
        try await sink.discardUnreferencedAttempt()
        try await sink.discardUnreferencedAttempt()
        #expect(try await provider.keys(prefix: prefix).isEmpty)
        #expect(try await provider.keys(prefix: ready.scope.prefix + "/") == siblingKeys)
        #expect(try await Data(collecting: ready.download(from: storage), upTo: 4) == Data("safe".utf8))
    }

    private func source(_ bytes: Data) -> StudyExportArchiveWriter.Source {
        var unread = bytes
        return { limit in
            let chunk = unread.prefix(limit)
            unread.removeFirst(chunk.count)
            return chunk
        }
    }
}
