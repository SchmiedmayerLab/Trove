//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import GroveFoundation


/// The byte representation of a packed Bundle. The caller owns graph validation and record commitments.
public enum RecordBundleTransport {
    public enum Failure: Error, Equatable {
        case tooLarge
        case invalidRepresentation
    }

    private static let chunkBytes = 64 * 1024
    private static let windowBytes = 8 * 1024 * 1024

    /// Select compression only after the identity representation fits the unchanged budgets.
    public static func submission(
        bundle: Data,
        records: [Components.Schemas.RecordBundleMember],
        limits: EventSubmissionLimits.Configuration,
        expectedIdentityWireBytes: Int? = nil
    ) throws -> Components.Schemas.RecordBundleSubmission {
        try Task.checkCancellation()
        guard !bundle.isEmpty else { throw Failure.invalidRepresentation }
        guard bundle.count <= limits.bundleBytes else { throw Failure.tooLarge }

        let encoder = encoder()
        var identity = Components.Schemas.RecordBundleSubmission(bundleBase64: "", records: records)
        let identitySize = try encoder.encode(identity).count + base64Length(bundle.count)
        guard identitySize <= limits.envelopeBytes else { throw Failure.tooLarge }
        if let expectedIdentityWireBytes, expectedIdentityWireBytes != identitySize {
            throw Failure.invalidRepresentation
        }
        try Task.checkCancellation()
        identity.bundleBase64 = bundle.base64EncodedString()
        guard try encoder.encode(identity).count == identitySize else { throw Failure.invalidRepresentation }

        // Compression is optional. A partial or oversized compressed result is discarded.
        var frame = Data()
        do {
            var compressor = try Zstd.StreamCompressor(
                sourceByteCount: bundle.count, maximumCompressedByteCount: bundle.count - 1
            )
            for start in stride(from: bundle.startIndex, to: bundle.endIndex, by: chunkBytes) {
                try Task.checkCancellation()
                let end = min(start + chunkBytes, bundle.endIndex)
                try compressor.write(bundle.subdata(in: start..<end)) { chunk in
                    try Task.checkCancellation()
                    frame.append(chunk)
                }
            }
            try compressor.finish { chunk in
                try Task.checkCancellation()
                frame.append(chunk)
            }
        } catch {
            try Task.checkCancellation()
            if error is CancellationError { throw CancellationError() }
            return identity
        }

        try Task.checkCancellation()
        var compressed = identity
        compressed.bundleBase64 = frame.base64EncodedString()
        compressed.bundleCompression = .init(encoding: .zstd, decodedByteCount: bundle.count)
        let compressedSize = try encoder.encode(compressed).count
        try Task.checkCancellation()
        return compressedSize < identitySize ? compressed : identity
    }

    /// Decode only after the caller has checked the HTTP body budget and authorized the source and installation.
    /// No partial bytes are returned on any failure.
    public static func decodedBundle(
        _ submission: Components.Schemas.RecordBundleSubmission,
        limits: EventSubmissionLimits.Configuration
    ) throws -> Data {
        try Task.checkCancellation()
        let value = submission.bundleBase64
        let encodedCount = value.utf8.count
        guard encodedCount <= limits.bundleBase64Bytes else { throw Failure.tooLarge }
        guard encodedCount > 0, encodedCount.isMultiple(of: 4) else { throw Failure.invalidRepresentation }
        let padding = value.hasSuffix("==") ? 2 : value.hasSuffix("=") ? 1 : 0
        let storedCount = (encodedCount / 4) * 3 - padding
        guard storedCount > 0 else { throw Failure.invalidRepresentation }
        guard storedCount <= limits.bundleBytes else { throw Failure.tooLarge }

        try validateCompressionEnvelope(submission, limits: limits)

        try Task.checkCancellation()
        guard let stored = Data(base64Encoded: value), stored.count == storedCount,
              stored.base64EncodedString() == value else { throw Failure.invalidRepresentation }
        try Task.checkCancellation()
        guard let compression = submission.bundleCompression else {
            return stored
        }
        return try decodeFrame(stored, expectedByteCount: compression.decodedByteCount)
    }

    private static func decodeFrame(_ stored: Data, expectedByteCount: Int) throws -> Data {
        var decoded = Data()
        do {
            var decompressor = try Zstd.StreamDecompressor(
                compressedByteCount: stored.count,
                decompressedByteCount: expectedByteCount,
                maximumWindowByteCount: windowBytes
            )
            for start in stride(from: stored.startIndex, to: stored.endIndex, by: chunkBytes) {
                try Task.checkCancellation()
                let end = min(start + chunkBytes, stored.endIndex)
                try decompressor.write(stored.subdata(in: start..<end)) { chunk in
                    try Task.checkCancellation()
                    decoded.append(chunk)
                }
            }
            try decompressor.finish()
            try Task.checkCancellation()
            return decoded
        } catch {
            try Task.checkCancellation()
            if error is CancellationError { throw CancellationError() }
            throw Failure.invalidRepresentation
        }
    }

    private static func validateCompressionEnvelope(
        _ submission: Components.Schemas.RecordBundleSubmission,
        limits: EventSubmissionLimits.Configuration
    ) throws {
        if let compression = submission.bundleCompression {
            guard compression.encoding == .zstd, compression.decodedByteCount > 0 else { throw Failure.invalidRepresentation }
            guard compression.decodedByteCount <= limits.bundleBytes else { throw Failure.tooLarge }
            // Keep the identity envelope budget even when the compact wire representation fits.
            var metadata = submission
            metadata.bundleBase64 = ""
            metadata.bundleCompression = nil
            guard try encoder().encode(metadata).count + base64Length(compression.decodedByteCount) <= limits.envelopeBytes else {
                throw Failure.tooLarge
            }
        }
    }

    private static func base64Length(_ count: Int) -> Int {
        ((count + 2) / 3) * 4
    }

    private static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(TroveDateTranscoder().encode(date))
        }
        return encoder
    }
}
