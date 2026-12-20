// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Crypto
import Foundation
import SotoS3
import Testing
@testable import TroveServer


actor ExportVersionFixture {
    typealias Reader = RecoveryExportVersionReader

    enum Alteration: String, Sendable, CaseIterable {
        case missing, wrongVersion, absentVersion, wrongLength, wrongType, wrongMetadata, incompleteMetadata, wrongDate, deleted, tampered
        case oversizedBody, truncatedBody
    }

    let rows: [Reader.Observation]
    let payloads: [String: Data]
    let alteration: Alteration?
    private(set) var requestedKeys: [String] = []

    init(rows: [Reader.Observation], payloads: [String: Data], alteration: Alteration? = nil) {
        self.rows = rows
        self.payloads = payloads
        self.alteration = alteration
    }

    func fetch(_ request: S3.GetObjectRequest) throws -> S3.GetObjectOutput {
        requestedKeys.append(request.key)
        guard let row = rows.first(where: { $0.key == request.key }), let bytes = payloads[row.key],
              request.bucket == row.target.bucket, request.expectedBucketOwner == row.target.expectedOwner,
              request.versionId == row.versionID, request.range == nil, request.partNumber == nil else {
            throw Reader.Failure.identityMismatch
        }
        let defect = row.logicalKey.hasSuffix("/roots") ? alteration : nil
        guard defect != .missing else { throw Reader.Failure.objectUnavailable }
        let body: Data
        switch defect {
        case .tampered: body = Data(repeating: 0, count: bytes.count)
        case .oversizedBody: body = bytes + Data([0])
        case .truncatedBody: body = Data(bytes.dropLast())
        default: body = bytes
        }
        return .init(
            body: .init(bytes: body),
            contentLength: Int64(bytes.count + (defect == .wrongLength ? 1 : 0)),
            contentType: defect == .wrongType ? "text/plain" : row.contentType,
            deleteMarker: defect == .deleted,
            lastModified: defect == .wrongDate ? row.lastModified.addingTimeInterval(1) : row.lastModified,
            metadata: defect == .wrongMetadata ? ["fixture": "other"] : row.metadata,
            missingMeta: defect == .incompleteMetadata ? 1 : 0,
            versionId: defect == .absentVersion ? nil : (defect == .wrongVersion ? "different-version" : row.versionID)
        )
    }
}


struct RecoveryExportVersionReaderTests {
    private typealias Reader = RecoveryExportVersionReader
    private typealias Format = StudyExportArchiveStorage

    private struct Archive {
        let descriptor: Format.Descriptor
        let target: Reader.Target
        let rows: [Reader.Observation]
        let payloads: [String: Data]

        var storedBytes: UInt64 { UInt64(rows.reduce(0) { $0 + $1.byteCount }) }

        func verify(_ inventory: [Reader.Observation], using transport: ExportVersionFixture) async throws -> [Reader.Observation] {
            try await Reader(fetch: { try await transport.fetch($0) }).verify(
                descriptor: descriptor, target: target, inventory: inventory, maximumObjects: rows.count, maximumStoredBytes: storedBytes
            )
        }
    }

    private func archive(metadata: [String: String] = [:]) async throws -> Archive {
        let storage = ObjectStorageService(provider: ArchiveTestStorage())
        let sink = try StudyExportArchiveSink(storage: storage, jobID: UUID(), segmentSize: 2)
        try await sink.write(Data("abcde".utf8))
        let descriptor = try await sink.finish()
        let scope = descriptor.scope
        // The fixture selects five exact object identities independently of the reader; no listing is used.
        let keys = [scope.rootsKey, scope.proofKey(level: 1, index: 0), scope.segmentKey(0), scope.segmentKey(1), scope.segmentKey(2)]
        let target = Reader.Target(bucket: "trove-export-recovery-fixture", expectedOwner: "111122223333")
        var rows: [Reader.Observation] = []
        var payloads: [String: Data] = [:]
        for (index, key) in keys.enumerated() {
            let bytes = try await storage.download(key: key, maximumBytes: 1024)
            let mirroredKey = "artifacts/" + key
            rows.append(.init(
                target: target,
                logicalKey: key,
                key: mirroredKey,
                versionID: "fixture-version-\(index)",
                lastModified: Date(timeIntervalSince1970: 1_700_000_000),
                byteCount: bytes.count,
                sha256: Data(SHA256.hash(data: bytes)),
                contentType: Format.contentType,
                metadata: metadata
            ))
            payloads[mirroredKey] = bytes
        }
        return .init(descriptor: descriptor, target: target, rows: rows, payloads: payloads)
    }

    @Test
    func readsExactlyTheDescriptorVersions() async throws {
        let archive = try await archive()
        let transport = ExportVersionFixture(rows: archive.rows, payloads: archive.payloads)
        let evidence = try await archive.verify(Array(archive.rows.reversed()), using: transport)
        let requested = await transport.requestedKeys
        #expect(evidence.count == 5)
        #expect(requested.count == 5)
        #expect(Set(requested) == Set(archive.rows.map(\.key)))
        #expect(Set(evidence.map(\.versionID)) == Set(archive.rows.map(\.versionID)))
    }

    @Test
    func refusesMatchingUnexpectedCustomMetadata() async throws {
        let archive = try await archive(metadata: ["fixture": "unexpected"])
        // The transport echoes the same metadata as the supplied inventory.
        let transport = ExportVersionFixture(rows: archive.rows, payloads: archive.payloads)
        await #expect(throws: Reader.Failure.invalidInventory) {
            _ = try await archive.verify(archive.rows, using: transport)
        }
        #expect(await transport.requestedKeys.isEmpty)
    }

    @Test
    func refusesDescriptorBudgetBeforeReadback() async throws {
        let archive = try await archive()
        let transport = ExportVersionFixture(rows: archive.rows, payloads: archive.payloads)
        let reader = Reader(fetch: { try await transport.fetch($0) })
        await #expect(throws: Format.Failure.recoveryBudgetExceeded) {
            _ = try await reader.verify(
                descriptor: archive.descriptor,
                target: archive.target,
                inventory: archive.rows,
                maximumObjects: archive.rows.count - 1,
                maximumStoredBytes: archive.storedBytes
            )
        }
        await #expect(throws: Format.Failure.recoveryBudgetExceeded) {
            _ = try await reader.verify(
                descriptor: archive.descriptor,
                target: archive.target,
                inventory: archive.rows,
                maximumObjects: archive.rows.count,
                maximumStoredBytes: archive.storedBytes - 1
            )
        }
        #expect(await transport.requestedKeys.isEmpty)
    }

    @Test(arguments: ExportVersionFixture.Alteration.allCases)
    func rejectsAlteredReadback(alteration: ExportVersionFixture.Alteration) async throws {
        let archive = try await archive()
        let transport = ExportVersionFixture(rows: archive.rows, payloads: archive.payloads, alteration: alteration)
        await #expect(throws: (any Error).self) {
            _ = try await archive.verify(archive.rows, using: transport)
        }
        #expect(await transport.requestedKeys.count == 1)
    }

    @Test(arguments: [
        "missing", "extra", "duplicate", "wrongBucket", "wrongOwner", "wrongKey", "unexpected",
        "null", "current", "latest", "emptyVersion", "digest", "length", "versionReuse"
    ])
    func rejectsInexactInventory(defect: String) async throws {
        let archive = try await archive()
        let transport = ExportVersionFixture(rows: archive.rows, payloads: archive.payloads)
        let first = try #require(archive.rows.first)
        let other = try #require(archive.rows.last)
        var inventory = archive.rows
        switch defect {
        case "missing": inventory.removeLast()
        case "extra": inventory.append(first)
        case "duplicate": inventory[0] = other
        default:
            let logicalKey = defect == "unexpected" ? archive.descriptor.scope.segmentKey(999) : first.logicalKey
            let bucket = defect == "wrongBucket" ? "other-fixture-bucket" : first.target.bucket
            let owner = defect == "wrongOwner" ? "999988887777" : first.target.expectedOwner
            let version: String
            switch defect {
            case "null", "current", "latest": version = defect
            case "emptyVersion": version = ""
            case "versionReuse": version = other.versionID
            default: version = first.versionID
            }
            inventory[0] = .init(
                target: .init(bucket: bucket, expectedOwner: owner),
                logicalKey: logicalKey,
                key: defect == "wrongKey" ? first.logicalKey : "artifacts/" + logicalKey,
                versionID: version,
                lastModified: first.lastModified,
                byteCount: first.byteCount + (defect == "length" ? 1 : 0),
                sha256: defect == "digest" ? Data(repeating: 0, count: 32) : first.sha256,
                contentType: first.contentType,
                metadata: first.metadata
            )
        }
        await #expect(throws: (any Error).self) {
            _ = try await archive.verify(inventory, using: transport)
        }
        #expect(await transport.requestedKeys.isEmpty)
    }
}
