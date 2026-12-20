//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import GroveFHIRContract
import TroveAPITypes


/// One source-specific transport Bundle. Only its original records are persisted or retried.
struct EventDeliveryBatch {
    struct Member {
        let attempt: EventDeliveryJournal.Attempt
        let record: ExchangeRecord
        let submission: Components.Schemas.RecordBundleMember

        init(_ attempt: EventDeliveryJournal.Attempt, recordings: [Components.Schemas.RecordingAttachmentBinding] = []) throws {
            let checkedRecord = attempt.commitment.checkedRecord
            guard checkedRecord.json == attempt.bytes else {
                throw EventSubmissionCommitment.ValidationError.invalidEnvelope
            }
            self.attempt = attempt
            record = checkedRecord
            submission = try .init(
                commitment: attempt.commitment.receiptLookup,
                recordings: recordings.isEmpty ? nil : recordings,
                entryFullUrls: ExchangeRecordBytes(record).entryFullURLs
            )
        }
    }

    private(set) var members: [Member] = []
    private var packer: ExchangeBundlePacker?
    private var bundleBytes = 0
    private var metadataBytes = 0
    // The JSON response array's opening and closing brackets.
    private var successResponseBytes = 2
    private let packedAt: Date
    private let limits: EventSubmissionLimits.Configuration

    init(packedAt: Date, limits: EventSubmissionLimits.Configuration = .standard) {
        self.packedAt = packedAt
        self.limits = limits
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

    /// The actual receipt has the same UUID, digest, identifier, node count and fixed-width date fields.
    /// This bounds an all-success response; a larger problem response remains subject to receipt recovery.
    private static func successReceiptBytes(_ commitment: EventSubmissionCommitment, encoder: JSONEncoder) throws -> Int {
        let receipt = Components.Schemas.EventReceipt(
            eventId: "00000000-0000-0000-0000-000000000000",
            sourceId: commitment.sourceID.uuidString.lowercased(),
            producerEventIdentifier: commitment.producerEventIdentifier,
            payloadSHA256: commitment.payloadSHA256,
            targetIntentSHA256: commitment.targetIntent.sha256,
            receivedAt: Date(timeIntervalSince1970: 0),
            nodeCount: commitment.nodeCount
        )
        return try encoder.encode(Components.Schemas.EventBatchResult.EventReceipt(receipt)).count
    }

    /// A later version, another kind/source, or the transport bounds starts a new Bundle.
    mutating func append(_ member: Member) throws -> Bool {
        guard member.attempt.bytes.count <= limits.recordBytes, members.count < limits.packedRecords,
              members.first.map({
                  $0.attempt.commitment.sourceID == member.attempt.commitment.sourceID && $0.record.kind == member.record.kind
              }) ?? true else {
            return false
        }
        let encoder = Self.encoder()
        let receiptBytes = try Self.successReceiptBytes(member.attempt.commitment, encoder: encoder)
        let nextResponseBytes = successResponseBytes + receiptBytes + (members.isEmpty ? 0 : 1)
        guard nextResponseBytes <= EventBatchResponseLimit.maximumBytes else {
            return false
        }
        // JSONEncoder writes array members exactly as standalone objects, with a comma between them.
        // Count each commitment once instead of repeatedly serializing the complete growing envelope.
        let existingMetadata = try members.isEmpty
            ? encoder.encode(Components.Schemas.RecordBundleSubmission(bundleBase64: "", records: [])).count
            : metadataBytes
        let nextMetadata = try existingMetadata + encoder.encode(member.submission).count + (members.isEmpty ? 0 : 1)
        if packer != nil, fits(bundleBytes + member.record.json.count + 1, metadata: nextMetadata) {
            // An original record's entire byte length bounds its added entry bytes, including the separator.
            // In the common case this proves the byte budget before insertion and avoids copying the packer's growing state.
            guard try packer?.insert(member.record) == .inserted,
                  let exactSize = try packer?.bundleByteCount(packedAt: packedAt) else {
                return false
            }
            bundleBytes = exactSize
        } else {
            // Near a byte boundary, let Grove deduplicate shared entries and measure the exact tentative Bundle.
            // Commit the candidate only if both the decoded and encoded budgets are satisfied.
            var candidate = packer ?? ExchangeBundlePacker(
                kind: member.record.kind,
                maximumRecords: limits.packedRecords,
                maximumBytes: limits.bundleBytes
            )
            guard try candidate.insert(member.record) == .inserted else {
                return false
            }
            let exactSize = try candidate.bundleByteCount(packedAt: packedAt)
            guard fits(exactSize, metadata: nextMetadata) else {
                return false
            }
            packer = candidate
            bundleBytes = exactSize
        }
        members.append(member)
        metadataBytes = nextMetadata
        successResponseBytes = nextResponseBytes
        return true
    }

    private func fits(_ bytes: Int, metadata: Int) -> Bool {
        bytes <= limits.bundleBytes && metadata + ((bytes + 2) / 3) * 4 <= limits.envelopeBytes
    }

    /// Materialize and validate once after membership is fixed, retaining the exact admission bounds.
    func submission() throws -> Components.Schemas.RecordBundleSubmission? {
        guard let packer else {
            return nil
        }
        let graph = try packer.bundle(packedAt: packedAt)
        guard graph.json.count == bundleBytes, fits(bundleBytes, metadata: metadataBytes) else {
            throw EventSubmissionCommitment.ValidationError.invalidEnvelope
        }
        return try RecordBundleTransport.submission(
            bundle: graph.json,
            records: members.map(\.submission),
            limits: limits,
            expectedIdentityWireBytes: metadataBytes + ((bundleBytes + 2) / 3) * 4
        )
    }
}
