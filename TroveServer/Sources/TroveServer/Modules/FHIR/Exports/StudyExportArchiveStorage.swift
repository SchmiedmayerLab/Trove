// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Crypto
import Foundation
import OpenAPIRuntime


/// Segments contain raw archive bytes. Leaves hash the segment bytes. A proof object
/// contains its children's two raw SHA-256 digests in left-to-right order. Its own
/// digest authenticates those bytes. The roots object concatenates the forest roots
/// in stream order and the descriptor pins its SHA-256.
enum StudyExportArchiveStorage {
    typealias ObjectReader = @Sendable (_ key: String, _ size: Int, _ digest: Data) async throws -> Data

    enum Failure: Error, Equatable {
        case invalidState
        case invalidDescriptor
        case archiveSizeOverflow
        case integrityMismatch
        case recoveryBudgetExceeded
    }

    struct Scope: Codable, Equatable, Sendable {
        let jobID: UUID
        let attemptID: UUID

        var prefix: String {
            "study-export-archives/v1/\(jobID.uuidString.lowercased())/\(attemptID.uuidString.lowercased())"
        }

        var rootsKey: String { "\(prefix)/roots" }

        func segmentKey(_ index: UInt64) -> String { "\(prefix)/segments/\(index)" }

        func proofKey(level: Int, index: UInt64) -> String { "\(prefix)/proofs/\(level)/\(index)" }
    }

    /// The authenticated key, length and digest of one required archive object. Version
    /// identities belong to the recovery inventory, which must bind these keys
    /// and digests to unambiguous, immutable readback independently.
    struct ObjectEvidence: Equatable, Sendable {
        let key: String
        let byteCount: Int
        let sha256: String
    }

    /// Persist all fields in the trusted ready-job record. In particular, never recover
    /// the root checksum or the scope from object storage or request data.
    struct Descriptor: Codable, Equatable, Sendable {
        let scope: Scope
        let byteCount: UInt64
        let segmentSize: Int
        let rootsSHA256: Data
        let contentSHA256: String

        func requireContent(byteCount: UInt64, sha256: String?) throws {
            guard self.byteCount == byteCount, contentSHA256 == sha256 else { throw Failure.integrityMismatch }
        }

        func download(
            from storage: ObjectStorageService, beforeYield: (@Sendable () async throws -> Void)? = nil
        ) throws -> HTTPBody {
            try validate()
            if byteCount == 0 {
                return HTTPBody(Data())
            }
            let length = Int64(exactly: byteCount).map(HTTPBody.Length.known) ?? .unknown
            let download = Download(
                readObject: { key, size, _ in try await storage.download(key: key, maximumBytes: size) },
                descriptor: self,
                beforeYield: beforeYield,
                collectEvidence: false
            )
            return HTTPBody(download, length: length, iterationBehavior: .single)
        }

        /// Closed recovery only. The caller must supply the trusted ready-job
        /// descriptor and isolated readback. No archive bytes or partial evidence
        /// leave this method, and matching historical bytes do not authorize release.
        /// The byte budget includes roots and proofs, not just archive content.
        func recoveryEvidence(
            from storage: ObjectStorageService, maximumObjects: Int, maximumStoredBytes: UInt64
        ) async throws -> [ObjectEvidence] {
            try await recoveryEvidence(maximumObjects: maximumObjects, maximumStoredBytes: maximumStoredBytes) { key, size, _ in
                try await storage.download(key: key, maximumBytes: size)
            }
        }

        /// The read-only adapter receives the expected digest before fetching the object. The descriptor still verifies
        /// the returned bytes itself, including the aggregate archive digest.
        func recoveryEvidence(
            maximumObjects: Int, maximumStoredBytes: UInt64, readObject: @escaping ObjectReader
        ) async throws -> [ObjectEvidence] {
            try Task.checkCancellation()
            let expectedObjects = try recoveryObjectCount(maximumObjects: maximumObjects, maximumStoredBytes: maximumStoredBytes)
            guard expectedObjects > 0 else {
                return []
            }
            let download = Download(readObject: readObject, descriptor: self, beforeYield: nil, collectEvidence: true)
            var iterator = download.makeAsyncIterator()
            while try await iterator.next() != nil {
                // Consume the same authenticated stream as the live download.
            }
            try Task.checkCancellation()
            guard iterator.remaining == 0, iterator.pending.isEmpty, iterator.objectEvidence.count == expectedObjects else {
                throw Failure.integrityMismatch
            }
            return iterator.objectEvidence.values.sorted { $0.key < $1.key }
        }

        private func validate() throws {
            guard (1...StudyExportArchiveStorage.segmentSize).contains(segmentSize),
                  rootsSHA256.count == StudyExportArchiveStorage.digestSize else {
                throw Failure.invalidDescriptor
            }
            if byteCount == 0 {
                let digest = SHA256.hash(data: Data())
                guard rootsSHA256 == Data(digest) else { throw Failure.invalidDescriptor }
                guard contentSHA256 == digest.map({ String(format: "%02x", $0) }).joined() else {
                    throw Failure.integrityMismatch
                }
            }
        }

        func recoveryObjectCount(maximumObjects: Int, maximumStoredBytes: UInt64) throws -> Int {
            try validate()
            guard maximumObjects >= 0 else { throw Failure.recoveryBudgetExceeded }
            guard byteCount > 0 else {
                return 0
            }
            let segments = (byteCount - 1) / UInt64(segmentSize) + 1
            let roots = UInt64(segments.nonzeroBitCount)
            // Each complete binary tree with n leaves has n-1 internal nodes.
            let proofs = segments - roots
            let (nodes, countOverflow) = segments.addingReportingOverflow(proofs)
            let (proofBytes, sizeOverflow) = proofs.multipliedReportingOverflow(by: UInt64(2 * digestSize))
            let rootBytes = roots * UInt64(digestSize)
            guard !countOverflow, nodes < UInt64(maximumObjects), !sizeOverflow,
                  byteCount <= maximumStoredBytes, rootBytes <= maximumStoredBytes - byteCount,
                  proofBytes <= maximumStoredBytes - byteCount - rootBytes else {
                throw Failure.recoveryBudgetExceeded
            }
            return Int(nodes + 1) // One roots object, plus the proof and segment nodes.
        }
    }

    private struct Download: AsyncSequence, Sendable {
        typealias Element = HTTPBody.ByteChunk

        struct Node {
            let level: Int
            let index: UInt64
            let digest: Data
        }

        struct AsyncIterator: AsyncIteratorProtocol {
            let readObject: ObjectReader
            let descriptor: Descriptor
            let beforeYield: (@Sendable () async throws -> Void)?
            let collectEvidence: Bool
            var objectEvidence: [String: ObjectEvidence] = [:]
            var pending: [Node] = []
            var remaining: UInt64
            var finished = false
            var contentHash = SHA256()

            mutating func next() async throws -> Element? {
                guard !finished else {
                    return nil
                }
                do {
                    try Task.checkCancellation()
                    guard remaining > 0 else {
                        finished = true
                        return nil
                    }
                    if pending.isEmpty { try await loadRoots() }
                    let segment = try await readNextSegment()
                    contentHash.update(data: segment)
                    // Hold back the final segment if the authenticated objects disagree with the manifest.
                    if remaining == 0 {
                        let digest = contentHash.finalize().map { String(format: "%02x", $0) }.joined()
                        guard digest == descriptor.contentSHA256 else { throw StudyExportArchiveStorage.Failure.integrityMismatch }
                    }
                    try await beforeYield?()
                    try Task.checkCancellation()
                    return ArraySlice(segment)
                } catch {
                    finished = true
                    throw error
                }
            }

            private mutating func loadRoots() async throws {
                let segmentSize = UInt64(descriptor.segmentSize)
                let count = (remaining - 1) / segmentSize + 1
                let roots = try await verifiedObject(
                    key: descriptor.scope.rootsKey,
                    size: count.nonzeroBitCount * digestSize,
                    digest: descriptor.rootsSHA256
                )

                // The roots form the binary decomposition of the segment count, in
                // left-to-right order. Push them in reverse for depth-first traversal.
                var end = count
                var digestEnd = roots.endIndex
                for level in 0..<UInt64.bitWidth where count & (UInt64(1) << level) != 0 {
                    end -= UInt64(1) << level
                    let start = digestEnd - digestSize
                    pending.append(Node(level: level, index: end >> level, digest: roots[start..<digestEnd]))
                    digestEnd = start
                }
            }

            private mutating func readNextSegment() async throws -> Data {
                while let node = pending.popLast() {
                    if node.level == 0 {
                        let size = Int(Swift.min(remaining, UInt64(descriptor.segmentSize)))
                        let segment = try await verifiedObject(
                            key: descriptor.scope.segmentKey(node.index), size: size, digest: node.digest
                        )
                        remaining -= UInt64(size)
                        return segment
                    }
                    let children = try await verifiedObject(
                        key: descriptor.scope.proofKey(level: node.level, index: node.index),
                        size: 2 * digestSize,
                        digest: node.digest
                    )
                    let level = node.level - 1
                    pending.append(Node(level: level, index: node.index * 2 + 1, digest: children.suffix(digestSize)))
                    pending.append(Node(level: level, index: node.index * 2, digest: children.prefix(digestSize)))
                }
                throw StudyExportArchiveStorage.Failure.integrityMismatch
            }

            private mutating func verifiedObject(key: String, size: Int, digest: Data) async throws -> Data {
                if collectEvidence, objectEvidence[key] != nil { throw StudyExportArchiveStorage.Failure.integrityMismatch }
                let bytes = try await readObject(key, size, digest)
                guard bytes.count == size else { throw StudyExportArchiveStorage.Failure.integrityMismatch }
                let actual = Data(SHA256.hash(data: bytes))
                guard actual == digest else {
                    throw StudyExportArchiveStorage.Failure.integrityMismatch
                }
                try Task.checkCancellation()
                if collectEvidence {
                    objectEvidence[key] = ObjectEvidence(
                        key: key, byteCount: size, sha256: actual.map { String(format: "%02x", $0) }.joined()
                    )
                }
                return bytes
            }
        }

        let readObject: ObjectReader
        let descriptor: Descriptor

        let beforeYield: (@Sendable () async throws -> Void)?
        let collectEvidence: Bool

        func makeAsyncIterator() -> AsyncIterator {
            AsyncIterator(
                readObject: readObject,
                descriptor: descriptor,
                beforeYield: beforeYield,
                collectEvidence: collectEvidence,
                remaining: descriptor.byteCount
            )
        }
    }

    static let segmentSize = 8 * 1024 * 1024
    static let digestSize = SHA256.byteCount
    static let contentType = "application/octet-stream"
}
