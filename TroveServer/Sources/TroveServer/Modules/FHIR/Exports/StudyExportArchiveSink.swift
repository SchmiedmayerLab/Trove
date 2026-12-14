// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Crypto
import Foundation


/// One private staging attempt for a StudyExportArchiveWriter. Pass `write` as the writer's
/// sink and call `finish` after the writer closes the tar stream successfully.
actor StudyExportArchiveSink {
    private typealias Format = StudyExportArchiveStorage

    private enum State {
        case open
        case busy
        case finished
        case failed
        case discarded
    }

    nonisolated let scope: StudyExportArchiveStorage.Scope

    private let storage: ObjectStorageService
    private let segmentSize: Int
    private var state = State.open
    private var buffer = Data()
    private var byteCount: UInt64 = 0
    private var contentHash = SHA256()
    private var attemptedSegments: UInt64 = 0
    private var attemptedRoots = false

    // Slot i holds the root of a complete subtree of 2^i segments, if present.
    private var roots = [Data?](repeating: nil, count: UInt64.bitWidth)

    init(storage: ObjectStorageService, jobID: UUID, attemptID: UUID = UUID(), segmentSize: Int = StudyExportArchiveStorage.segmentSize) throws {
        guard (1...Format.segmentSize).contains(segmentSize) else { throw Format.Failure.invalidDescriptor }
        self.storage = storage
        self.segmentSize = segmentSize
        self.scope = .init(jobID: jobID, attemptID: attemptID)
    }

    func write(_ bytes: Data) async throws {
        guard state == .open else { throw Format.Failure.invalidState }
        state = .busy
        do {
            try Task.checkCancellation()
            let (total, overflow) = byteCount.addingReportingOverflow(UInt64(bytes.count))
            guard !overflow else { throw Format.Failure.archiveSizeOverflow }
            var offset = bytes.startIndex
            while offset < bytes.endIndex {
                let next = offset + min(segmentSize - buffer.count, bytes.endIndex - offset)
                buffer.append(contentsOf: bytes[offset..<next])
                offset = next
                if buffer.count == segmentSize { try await flushSegment() }
            }
            try Task.checkCancellation()
            contentHash.update(data: bytes)
            byteCount = total
            state = .open
        } catch {
            state = .failed
            throw error
        }
    }

    func finish() async throws -> StudyExportArchiveStorage.Descriptor {
        guard state == .open else { throw Format.Failure.invalidState }
        state = .busy
        do {
            try Task.checkCancellation()
            if !buffer.isEmpty { try await flushSegment() }
            var manifest = Data()
            for digest in roots.reversed().compactMap({ $0 }) {
                manifest.append(digest)
            }
            if !manifest.isEmpty {
                attemptedRoots = true
                try await upload(manifest, key: scope.rootsKey)
            }
            state = .finished
            return .init(
                scope: scope,
                byteCount: byteCount,
                segmentSize: segmentSize,
                rootsSHA256: Data(SHA256.hash(data: manifest)),
                contentSHA256: contentHash.finalize().map { String(format: "%02x", $0) }.joined()
            )
        } catch {
            state = .failed
            throw error
        }
    }

    /// Use after a write failure or after establishing that the ready-job transaction
    /// did not retain this attempt. If commit is ambiguous, preserve it until the caller
    /// can reconcile the authoritative job record. Use an uncancelled task for cleanup.
    /// A retry repeats idempotent deletes. Reconcile again after any uncertain PUT
    /// has settled, since the provider cannot fence a late write to this prefix.
    func discardUnreferencedAttempt() async throws {
        guard state != .busy else { throw Format.Failure.invalidState }
        state = .busy
        buffer = Data()
        do {
            try Task.checkCancellation()
            if attemptedRoots { try await storage.delete(key: scope.rootsKey) }
            for index in 0..<attemptedSegments {
                try Task.checkCancellation()
                try await storage.delete(key: scope.segmentKey(index))
            }
            // Every completed pair could have produced a proof PUT. Deletes also
            // cover the last segment's partially written tree and absent proofs.
            var nodes = attemptedSegments / 2
            var level = 1
            while nodes > 0 {
                for index in 0..<nodes {
                    try Task.checkCancellation()
                    try await storage.delete(key: scope.proofKey(level: level, index: index))
                }
                nodes /= 2
                level += 1
            }
            state = .discarded
        } catch {
            state = .failed
            throw error
        }
    }

    private func flushSegment() async throws {
        let segment = buffer
        buffer = Data()
        var index = attemptedSegments
        attemptedSegments += 1
        try await upload(segment, key: scope.segmentKey(index))
        var digest = Data(SHA256.hash(data: segment))
        var level = 0
        while let left = roots[level] {
            var children = left
            children.append(digest)
            roots[level] = nil
            level += 1
            index /= 2
            try await upload(children, key: scope.proofKey(level: level, index: index))
            digest = Data(SHA256.hash(data: children))
        }
        roots[level] = digest
    }

    private func upload(_ bytes: Data, key: String) async throws {
        try Task.checkCancellation()
        try await storage.upload(data: bytes, key: key, contentType: Format.contentType)
        try Task.checkCancellation()
    }
}
