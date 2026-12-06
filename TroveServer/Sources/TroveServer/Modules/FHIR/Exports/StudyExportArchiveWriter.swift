// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Crypto
import Foundation
import enum ModelsR4.ResourceType


/// Writes one uncompressed PAX tar archive to a sequential sink. The sink must consume
/// each chunk before returning. Discard pending output if a read or write fails or is cancelled.
struct StudyExportArchiveWriter: ~Copyable {
    /// The source must return at most the requested number of bytes, with empty data at EOF.
    typealias Source = (_ maximumCount: Int) async throws -> Data
    typealias Sink = (Data) async throws -> Void

    enum Member: Sendable {
        /// Part numbers start at one. The type is the canonical FHIR R4 resource name.
        case ndjson(type: String, part: UInt64)
        /// The selector is the caller's stable identifier for a measurement partition.
        case measurementNDJSON(selector: String, part: UInt64)
        /// A single filename for the original, immutable bytes of the published definition.
        case definition(filename: String)
        case clinicalMembership
        case omissionCounts
        case codebook

        private static func measurementPath(selector: String, part: UInt64, sequence: UInt64) throws -> String {
            guard part > 0 else { throw Failure.invalidPartNumber }
            let bytes = Array(selector.utf8.prefix(256))
            guard !bytes.isEmpty, bytes.count <= 255 else { throw Failure.invalidPath }
            // Lowercase hex preserves the exact selector bytes under case folding and
            // Unicode normalization. Split at 127 bytes to keep each component portable.
            let components = stride(from: 0, to: bytes.count, by: 127).map { offset in
                bytes[offset..<min(offset + 127, bytes.count)]
                    .map { String(format: "%02x", $0) }
                    .joined()
            }
            return "data/measurement-selectors/\(components.joined(separator: "/"))/part-\(part)-\(sequence).ndjson"
        }

        fileprivate func archivePath(sequence: UInt64) throws -> String {
            switch self {
            case let .ndjson(type, part):
                // The R4 names are ASCII and unique under case folding.
                guard let resourceType = ModelsR4.ResourceType(rawValue: type),
                      resourceType.rawValue.utf8.elementsEqual(type.utf8) else { throw Failure.invalidPath }
                guard part > 0 else { throw Failure.invalidPartNumber }
                return "data/\(type)/part-\(part)-\(sequence).ndjson"
            case let .measurementNDJSON(selector, part):
                return try Self.measurementPath(selector: selector, part: part, sequence: sequence)
            case let .definition(filename):
                guard StudyExportTar.isPortableComponent(filename) else { throw Failure.invalidPath }
                return "definitions/\(sequence)/\(filename)"
            case .clinicalMembership:
                return "clinical-membership.ndjson"
            case .omissionCounts:
                return StudyExportArchiveWriter.omissionCountsPath
            case .codebook:
                return "codebook.json"
            }
        }
    }

    struct FileReceipt: Encodable, Equatable, Sendable {
        let path: String
        let byteCount: UInt64
        let sha256: String
    }

    /// Archive metadata for the caller to store separately from manifest.json.
    struct Receipt: Equatable, Sendable {
        let byteCount: UInt64
        let sha256: String
        let manifest: FileReceipt
    }

    enum Failure: Error, Equatable {
        case invalidPath
        case invalidPartNumber
        case invalidNDJSONLine
        case duplicateCodebook
        case duplicateClinicalMembership
        case duplicateOmissionCounts
        case missingCodebook
        case invalidState
        case unexpectedEndOfSource
        case sourceExceededReadSize
        case trailingSourceBytes
        case archiveSizeOverflow
    }

    static let omissionCountsPath = "omission-counts.ndjson"
    static let chunkSize = 64 * 1024

    private let write: Sink
    private var sha256 = SHA256()
    private var byteCount: UInt64 = 0
    private var fileCount: UInt64 = 0
    private var hasCodebook = false
    private var hasClinicalMembership = false
    private var hasOmissionCounts = false
    private var isOpen = true

    init(write: @escaping Sink) {
        self.write = write
    }

    private static func hex(_ digest: SHA256.Digest) -> String {
        digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Appends a file in caller order and returns its generated path and checksum for
    /// the manifest. A one-based archive sequence keeps paths distinct even on
    /// case-insensitive or Unicode-normalizing filesystems. The caller supplies stable
    /// byte counts and encoded content and can spool sources of unknown length one at a time.
    nonisolated(nonsending) mutating func append(_ member: Member, byteCount: UInt64, read: Source) async throws -> FileReceipt {
        guard isOpen else { throw Failure.invalidState }
        // Each successful append accounts for at least one archive block in byteCount.
        let sequence = fileCount + 1
        let path = try member.archivePath(sequence: sequence)
        if case .codebook = member, hasCodebook {
            throw Failure.duplicateCodebook
        }
        if case .clinicalMembership = member, hasClinicalMembership {
            throw Failure.duplicateClinicalMembership
        }

        if case .omissionCounts = member, hasOmissionCounts {
            throw Failure.duplicateOmissionCounts
        }

        isOpen = false
        let receipt = try await writeFile(path: path, byteCount: byteCount, read: read)
        try Task.checkCancellation()
        if case .codebook = member {
            hasCodebook = true
        }
        if case .clinicalMembership = member {
            hasClinicalMembership = true
        }
        if case .omissionCounts = member {
            hasOmissionCounts = true
        }
        fileCount = sequence
        isOpen = true
        return receipt
    }

    /// Writes manifest.json last and closes the archive. The manifest can be spooled as
    /// receipts arrive and supplied here as stable bytes. Its own checksum is returned
    /// separately along with the archive's checksum and size.
    nonisolated(nonsending) mutating func finish(manifestByteCount: UInt64, readManifest: Source) async throws -> Receipt {
        guard isOpen else { throw Failure.invalidState }
        guard hasCodebook else { throw Failure.missingCodebook }

        isOpen = false
        let manifest = try await writeFile(path: "manifest.json", byteCount: manifestByteCount, read: readManifest)
        try await emit(Data(count: 2 * StudyExportTar.blockSize))
        let receipt = Receipt(byteCount: byteCount, sha256: Self.hex(sha256.finalize()), manifest: manifest)
        try Task.checkCancellation()
        return receipt
    }

    nonisolated(nonsending) private mutating func writeFile(path: String, byteCount: UInt64, read: Source) async throws -> FileReceipt {
        try await emit(StudyExportTar.headers(path: path, byteCount: byteCount))

        var remaining = byteCount
        var fileHash = SHA256()
        while remaining > 0 {
            let requested = Int(min(remaining, UInt64(Self.chunkSize)))
            let chunk = try await read(requested)
            guard !chunk.isEmpty else { throw Failure.unexpectedEndOfSource }
            guard chunk.count <= requested else { throw Failure.sourceExceededReadSize }
            try await emit(chunk)
            fileHash.update(data: chunk)
            remaining -= UInt64(chunk.count)
        }
        guard try await read(1).isEmpty else { throw Failure.trailingSourceBytes }

        let padding = StudyExportTar.padding(for: byteCount)
        if padding > 0 {
            try await emit(Data(count: padding))
        }
        return FileReceipt(path: path, byteCount: byteCount, sha256: Self.hex(fileHash.finalize()))
    }

    nonisolated(nonsending) private mutating func emit(_ bytes: Data) async throws {
        try Task.checkCancellation()
        let (total, overflow) = byteCount.addingReportingOverflow(UInt64(bytes.count))
        guard !overflow else { throw Failure.archiveSizeOverflow }
        try await write(bytes)
        try Task.checkCancellation()
        sha256.update(data: bytes)
        byteCount = total
    }
}
