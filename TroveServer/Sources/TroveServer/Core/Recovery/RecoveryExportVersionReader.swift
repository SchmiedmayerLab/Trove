// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import SotoS3


/// Closed historical recovery. The caller supplies the independently bound backup target and immutable observations,
/// selected for one trusted descriptor and recovery generation. This reader has no listing or mutation interface.
struct RecoveryExportVersionReader: Sendable {
    typealias Fetch = @Sendable (S3.GetObjectRequest) async throws -> S3.GetObjectOutput

    enum Failure: Error, Equatable {
        case invalidInventory
        case objectUnavailable
        case identityMismatch
    }

    struct Target: Sendable {
        let bucket: String
        let expectedOwner: String

        func validate() throws {
            guard S3RecoveryJournalConfiguration.isOrdinaryBucket(bucket),
                  expectedOwner.utf8.count == 12, expectedOwner.utf8.allSatisfy({ (48...57).contains($0) }) else {
                throw Failure.invalidInventory
            }
        }
    }

    /// Private planner evidence: exact backup reference and observed content. SHA-256 is the raw 32-byte digest.
    struct Observation: Sendable {
        let target: Target
        let logicalKey: String
        let key: String
        let versionID: String
        let lastModified: Date
        let byteCount: Int
        let sha256: Data
        let contentType: String
        let metadata: [String: String]
    }

    private let fetch: Fetch

    /// The injected fetch must perform one SDK GetObject on the verified regional endpoint with read-only authority,
    /// no retries or redirects, and unambiguous response headers. Client configuration belongs to recovery integration.
    init(fetch: @escaping Fetch) {
        self.fetch = fetch
    }

    private static func index(
        _ inventory: [Observation], target: Target, scope: StudyExportArchiveStorage.Scope, maximumStoredBytes: UInt64
    ) throws -> [String: Observation] {
        var rows: [String: Observation] = [:]
        var versions = Set<String>()
        var remaining = maximumStoredBytes
        for row in inventory {
            try Task.checkCancellation()
            guard row.target.bucket.utf8.elementsEqual(target.bucket.utf8), row.target.expectedOwner.utf8.elementsEqual(target.expectedOwner.utf8),
                  row.logicalKey.utf8.starts(with: (scope.prefix + "/").utf8), row.key.utf8.elementsEqual(("artifacts/" + row.logicalKey).utf8),
                  row.key.utf8.count <= 1024, row.key.utf8.allSatisfy({ (33...126).contains($0) }), validVersion(row.versionID),
                  row.lastModified.timeIntervalSince1970.isFinite, (1...StudyExportArchiveStorage.segmentSize).contains(row.byteCount),
                  UInt64(row.byteCount) <= remaining, row.sha256.count == 32,
                  row.contentType.utf8.elementsEqual(StudyExportArchiveStorage.contentType.utf8), row.metadata.isEmpty,
                  rows.updateValue(row, forKey: row.logicalKey) == nil, versions.insert(row.versionID).inserted else {
                throw Failure.invalidInventory
            }
            remaining -= UInt64(row.byteCount)
        }
        return rows
    }

    private static func validVersion(_ version: String) -> Bool {
        (1...1024).contains(version.utf8.count) && version.utf8.allSatisfy { (33...126).contains($0) }
            && !["null", "current", "latest"].contains(version.lowercased())
    }

    /// Returns only the independently supplied observations whose versioned bytes have all authenticated against
    /// the descriptor. No partial evidence or raw archive bytes are released. Only descriptor-requested objects are read.
    func verify(
        descriptor: StudyExportArchiveStorage.Descriptor,
        target: Target,
        inventory: [Observation],
        maximumObjects: Int,
        maximumStoredBytes: UInt64
    ) async throws -> [Observation] {
        try Task.checkCancellation()
        let requiredCount = try descriptor.recoveryObjectCount(maximumObjects: maximumObjects, maximumStoredBytes: maximumStoredBytes)
        try target.validate()
        guard inventory.count == requiredCount else { throw Failure.invalidInventory }
        let observations = try Self.index(inventory, target: target, scope: descriptor.scope, maximumStoredBytes: maximumStoredBytes)
        let evidence = try await descriptor.recoveryEvidence(
            maximumObjects: maximumObjects, maximumStoredBytes: maximumStoredBytes
        ) { key, size, digest in
            guard let row = observations[key], row.byteCount == size, row.sha256 == digest else { throw Failure.identityMismatch }
            return try await self.read(row)
        }
        guard Set(evidence.map(\.key)) == Set(observations.keys) else { throw Failure.identityMismatch }
        return inventory.sorted { $0.logicalKey < $1.logicalKey }
    }

    private func read(_ row: Observation) async throws -> Data {
        do {
            try Task.checkCancellation()
            let response = try await fetch(.init(
                bucket: row.target.bucket, expectedBucketOwner: row.target.expectedOwner, key: row.key, versionId: row.versionID
            ))
            let metadata = response.metadata ?? [:]
            guard response.versionId?.utf8.elementsEqual(row.versionID.utf8) == true, response.lastModified == row.lastModified,
                  response.contentLength == Int64(row.byteCount), response.body.length.map({ $0 == row.byteCount }) != false,
                  response.deleteMarker != true, response.contentRange == nil, response.contentEncoding == nil,
                  response.contentType?.utf8.elementsEqual(row.contentType.utf8) == true, (response.missingMeta ?? 0) == 0,
                  metadata.isEmpty else {
                throw Failure.identityMismatch
            }
            let body = try await response.body.collect(upTo: row.byteCount)
            guard body.readableBytes == row.byteCount else { throw Failure.identityMismatch }
            try Task.checkCancellation()
            return Data(body.readableBytesView) // The descriptor authenticates this exact length and digest.
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as Failure {
            throw error
        } catch {
            try Task.checkCancellation()
            throw Failure.objectUnavailable
        }
    }
}
