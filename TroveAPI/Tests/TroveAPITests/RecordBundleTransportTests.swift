//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import Testing
import TroveAPITypes


struct RecordBundleTransportTests {
    private let limits = EventSubmissionLimits.Configuration.standard

    @Test
    func compressesOnlyWhenCompleteWireEnvelopeShrinks() throws {
        for bytes in [Data("{}".utf8), Data(repeating: 97, count: 32), Data(repeating: 97, count: 16_384)] {
            let encoded = try RecordBundleTransport.submission(bundle: bytes, records: [], limits: limits)
            #expect(try RecordBundleTransport.decodedBundle(encoded, limits: limits) == bytes)
            if bytes.count <= 32 {
                #expect(encoded.bundleCompression == nil)
                #expect(encoded.bundleBase64 == bytes.base64EncodedString())
            } else {
                #expect(encoded.bundleCompression?.encoding == .zstd)
                #expect(encoded.bundleCompression?.decodedByteCount == bytes.count)
                let identity = Components.Schemas.RecordBundleSubmission(bundleBase64: bytes.base64EncodedString(), records: [])
                let compressedSize = try JSONEncoder().encode(encoded).count
                let identitySize = try JSONEncoder().encode(identity).count
                #expect(compressedSize < identitySize)
            }
        }
    }

    @Test
    func fullConfiguredDecodedBudgetRoundTripsWithoutIncreasingLimits() throws {
        let ceiling = try EventSubmissionLimits.Configuration(
            recordBytes: EventSubmissionLimits.maximumEventBytes,
            bundleBytes: EventSubmissionLimits.maximumBundleBytes,
            envelopeBytes: EventSubmissionLimits.maximumEnvelopeBytes
        )
        let bytes = Data(repeating: 97, count: ceiling.bundleBytes)
        let request = try RecordBundleTransport.submission(bundle: bytes, records: [], limits: ceiling)
        #expect(request.bundleCompression?.decodedByteCount == ceiling.bundleBytes)
        #expect(try RecordBundleTransport.decodedBundle(request, limits: ceiling) == bytes)
        #expect(throws: RecordBundleTransport.Failure.tooLarge) {
            try RecordBundleTransport.decodedBundle(request, limits: limits)
        }
        #expect(throws: RecordBundleTransport.Failure.tooLarge) {
            try RecordBundleTransport.submission(bundle: bytes + Data([1]), records: [], limits: ceiling)
        }
    }

    @Test(arguments: ["short", "long", "zero", "negative", "truncated", "trailing", "concatenated", "base64"])
    func invalidRepresentationDoesNotReturnPartialOutput(change: String) throws {
        let original = Data(repeating: 97, count: 8_192)
        var request = try RecordBundleTransport.submission(bundle: original, records: [], limits: limits)
        var descriptor = try #require(request.bundleCompression)
        let frame = try #require(Data(base64Encoded: request.bundleBase64))
        switch change {
        case "short": descriptor.decodedByteCount -= 1
        case "long": descriptor.decodedByteCount += 1
        case "zero": descriptor.decodedByteCount = 0
        case "negative": descriptor.decodedByteCount = -1
        case "truncated": request.bundleBase64 = Data(frame.dropLast()).base64EncodedString()
        case "trailing": request.bundleBase64 = (frame + Data([1])).base64EncodedString()
        case "concatenated": request.bundleBase64 = (frame + frame).base64EncodedString()
        default: request.bundleBase64 += " "
        }
        request.bundleCompression = descriptor
        #expect(throws: RecordBundleTransport.Failure.invalidRepresentation) {
            try RecordBundleTransport.decodedBundle(request, limits: limits)
        }
    }

    @Test(arguments: [
        #"{"bundleBase64":"eA==","bundleCompression":{"encoding":"gzip","decodedByteCount":1},"records":[]}"#,
        #"{"bundleBase64":"eA==","bundleCompression":{"encoding":"zstd"},"records":[]}"#,
        #"{"bundleBase64":"eA==","bundleCompression":{"encoding":"zstd","decodedByteCount":1,"other":true},"records":[]}"#
    ])
    func generatedDecoderRejectsUnknownOrIncompleteDescriptor(json: String) {
        #expect(throws: (any Error).self) {
            try JSONDecoder().decode(Components.Schemas.RecordBundleSubmission.self, from: Data(json.utf8))
        }
    }

    @Test
    func decoderWindowIsIndependentOfDeclaredOutputLength() throws {
        // One ordinary frame, one raw byte, no declared frame content size, a 16 MiB history window.
        // The output count fits the configured byte budget but the history window does not.
        let frame = Data([0x28, 0xb5, 0x2f, 0xfd, 0x00, 0x70, 0x09, 0x00, 0x00, 0x78])
        let request = Components.Schemas.RecordBundleSubmission(
            bundleBase64: frame.base64EncodedString(),
            bundleCompression: .init(encoding: .zstd, decodedByteCount: 1),
            records: []
        )
        #expect(throws: RecordBundleTransport.Failure.invalidRepresentation) {
            try RecordBundleTransport.decodedBundle(request, limits: limits)
        }
    }

    @Test
    func cancelledCodecDoesNotReturnAnIdentityFallbackOrDecodedData() async throws {
        let request = try RecordBundleTransport.submission(bundle: Data(repeating: 97, count: 8_192), records: [], limits: limits)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            #expect(throws: CancellationError.self) {
                try RecordBundleTransport.submission(bundle: Data(repeating: 97, count: 8_192), records: [], limits: limits)
            }
            #expect(throws: CancellationError.self) {
                try RecordBundleTransport.decodedBundle(request, limits: limits)
            }
        }
        await task.value
    }

    @Test
    func exactStoredByteLimitIsCheckedEvenWithTheSameBase64Length() throws {
        let small = try EventSubmissionLimits.Configuration(recordBytes: 1, bundleBytes: 1_025, envelopeBytes: 2_392)
        let request = Components.Schemas.RecordBundleSubmission(
            bundleBase64: Data(repeating: 1, count: 1_026).base64EncodedString(), records: []
        )
        #expect(request.bundleBase64.utf8.count == small.bundleBase64Bytes)
        #expect(throws: RecordBundleTransport.Failure.tooLarge) {
            try RecordBundleTransport.decodedBundle(request, limits: small)
        }
    }

    @Test
    func compressedEnvelopeCannotIncreaseTheExistingIdentityBudget() throws {
        let small = try EventSubmissionLimits.Configuration(recordBytes: 1, bundleBytes: 1_025, envelopeBytes: 2_392)
        let bytes = Data(repeating: 97, count: 1_025)
        var request = try RecordBundleTransport.submission(bundle: bytes, records: [], limits: small)
        try #require(request.bundleCompression != nil)
        request.records = [
            .init(
                commitment: .init(
                    producerEventIdentifier: .init(system: "urn:test", value: "record"),
                    payloadSHA256: String(repeating: "a", count: 64),
                    targets: []
                ),
                entryFullUrls: ["urn:test:" + String(repeating: "a", count: 1_000)]
            )
        ]
        #expect(try JSONEncoder().encode(request).count < small.envelopeBytes)
        #expect(throws: RecordBundleTransport.Failure.tooLarge) {
            try RecordBundleTransport.decodedBundle(request, limits: small)
        }
    }
}
