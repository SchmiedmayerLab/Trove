// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import Synchronization


/// Publication archives prefetched before the export transaction takes participant, enrollment and study locks.
/// Capture reads one archive at a time and revalidates it against the retained record.
struct TaskExportObjects: Sendable {
    final class Spool: Sendable {
        private let file: Mutex<FileHandle>

        init() throws {
            file = Mutex(try StudyExportArchiveContents.openSpool())
        }

        func append(_ bytes: Data) throws -> UInt64 {
            try file.withLock { handle in
                let offset = try handle.seekToEnd()
                try handle.write(contentsOf: bytes)
                return offset
            }
        }

        func read(at offset: UInt64, count: Int) throws -> Data {
            // Keep the seek and read together even if multiple tasks share the spool.
            try file.withLock { handle in
                try handle.seek(toOffset: offset)
                guard let bytes = try handle.read(upToCount: count), bytes.count == count else {
                    throw ServerError.internalServerError("Prefetched publication archive is incomplete")
                }
                return bytes
            }
        }

        deinit {
            file.withLock { try? $0.close() }
        }
    }

    private struct Receipt: Codable {
        let key: String
        let digest: String
        let count: Int
    }

    /// Holds the ordered archive references on disk until the planning transaction ends.
    struct PrefetchPlan: Sendable {
        fileprivate struct Reference {
            let publicationID: UUID
            let artifactID: UUID
        }

        private static let uuidWidth = MemoryLayout<uuid_t>.size
        private let file: Spool
        fileprivate private(set) var recordCount: UInt64 = 0
        fileprivate var isEmpty: Bool { recordCount == 0 }

        fileprivate init() throws {
            file = try Spool()
        }

        fileprivate mutating func append(_ reference: Reference) throws {
            var bytes = withUnsafeBytes(of: reference.publicationID.uuid) { Data($0) }
            withUnsafeBytes(of: reference.artifactID.uuid) { bytes.append(contentsOf: $0) }
            _ = try file.append(bytes)
            recordCount += 1
        }

        fileprivate func reference(at index: UInt64) throws -> Reference {
            let width = 2 * Self.uuidWidth
            let bytes = try file.read(at: index * UInt64(width), count: width)
            return bytes.withUnsafeBytes {
                Reference(
                    publicationID: UUID(uuid: $0.loadUnaligned(as: uuid_t.self)),
                    artifactID: UUID(uuid: $0.loadUnaligned(fromByteOffset: Self.uuidWidth, as: uuid_t.self))
                )
            }
        }
    }

    private struct Archives: Sendable {
        private static let idWidth = MemoryLayout<uuid_t>.size
        private static let integerWidth = MemoryLayout<UInt64>.size
        private static let recordWidth = idWidth + 2 * integerWidth

        private let index: Spool
        private let payload: Spool
        private var recordCount: UInt64 = 0

        init() throws {
            index = try Spool()
            payload = try Spool()
        }

        /// Each index record holds the UUID, the payload offset and the receipt length.
        /// The receipt is followed by the original archive bytes in the payload spool.
        mutating func append(_ bytes: Data, id: UUID, expected: (key: String, digest: String)) throws {
            let receipt = try JSONEncoder().encode(Receipt(key: expected.key, digest: expected.digest, count: bytes.count))
            let offset = try payload.append(receipt)
            _ = try payload.append(bytes)

            var record = withUnsafeBytes(of: id.uuid) { Data($0) }
            withUnsafeBytes(of: offset.bigEndian) { record.append(contentsOf: $0) }
            withUnsafeBytes(of: UInt64(receipt.count).bigEndian) { record.append(contentsOf: $0) }
            _ = try index.append(record)
            recordCount += 1
        }

        func read(id: UUID, expected: (key: String, digest: String)) throws -> Data? {
            guard let (offset, length) = try find(id) else {
                return nil
            }
            let receipt = try JSONDecoder().decode(Receipt.self, from: payload.read(at: offset, count: length))
            guard receipt.key == expected.key, receipt.digest == expected.digest else {
                return nil
            }
            return try payload.read(at: offset + UInt64(length), count: receipt.count)
        }

        private func find(_ id: UUID) throws -> (offset: UInt64, length: Int)? {
            var lower: UInt64 = 0
            var upper = recordCount
            while lower < upper {
                let middle = lower + (upper - lower) / 2
                let record = try index.read(at: middle * UInt64(Self.recordWidth), count: Self.recordWidth)
                let candidate = record.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
                if candidate == id {
                    return try record.withUnsafeBytes { buffer in
                        let offset = UInt64(bigEndian: buffer.loadUnaligned(fromByteOffset: Self.idWidth, as: UInt64.self))
                        let length = UInt64(bigEndian: buffer.loadUnaligned(fromByteOffset: Self.idWidth + Self.integerWidth, as: UInt64.self))
                        guard let count = Int(exactly: length), count > 0 else { throw ServerError.unexpectedError }
                        return (offset, count)
                    }
                }
                if candidate < id {
                    lower = middle + 1
                } else {
                    upper = middle
                }
            }
            return nil
        }
    }

    private let archives: Archives?

    init() {
        archives = nil
    }

    private init(archives: Archives?) {
        self.archives = archives
    }

    /// Plans one bounded task page at a time from the caller's consistent database snapshot.
    static func plan(page: (TaskExportMember.PrefetchCursor?) async throws -> TaskExportMember.PrefetchPage) async throws -> PrefetchPlan {
        try Task.checkCancellation()
        var plan = try PrefetchPlan()
        var previous: UUID?
        var after: TaskExportMember.PrefetchCursor?
        repeat {
            try Task.checkCancellation()
            let current = try await page(after)
            try Task.checkCancellation()
            for task in current.members {
                try Task.checkCancellation()
                let instrument = task.instrument
                let id = instrument.artifactID
                guard previous != id else { continue }
                // Canonical UUID text and PostgreSQL UUIDs sort in UUID byte order.
                guard previous.map({ $0 < id }) ?? true else { throw ServerError.unexpectedError }
                try plan.append(.init(publicationID: instrument.publicationID, artifactID: id))
                previous = id
            }
            after = current.next
        } while after != nil
        return plan
    }

    /// Downloads the exact retained archives after the database planning transaction closes.
    static func fetch(_ plan: PrefetchPlan, custody: StudyArtifactScope, using artifacts: ArtifactStore) async throws -> Self {
        try Task.checkCancellation()
        guard !plan.isEmpty else {
            return Self()
        }
        var archives = try Archives()
        for index in 0..<plan.recordCount {
            try Task.checkCancellation()
            let reference = try plan.reference(at: index)
            guard let publication = try await PublishedStudy.find(reference.publicationID, on: artifacts.database),
                  publication.$study.id == custody.studyID, publication.artifactID == reference.artifactID else {
                throw ServerError.forbidden
            }
            let expected = (key: publication.bundleKey, digest: publication.bundleDigest)
            let bytes = try await artifacts.download(
                id: reference.artifactID, ownerID: custody.studyID, purpose: .publication, expected: expected, scope: .study(custody)
            )
            try Task.checkCancellation()
            try archives.append(bytes, id: reference.artifactID, expected: expected)
        }
        return Self(archives: archives)
    }

    /// The bytes read before the transaction, checked against the current retained record.
    /// A member that was not read before the transaction started asks the caller to retry.
    func bytes(
        id: UUID, custody: StudyArtifactScope, expected: (key: String, digest: String), using artifacts: ArtifactStore
    ) async throws -> Data {
        try Task.checkCancellation()
        guard let bytes = try archives?.read(id: id, expected: expected) else {
            throw ServerError.conflict("Study tasks changed; retry the same request")
        }
        return try await artifacts.checkPublication(bytes, id: id, expected: expected, custody: custody)
    }
}
