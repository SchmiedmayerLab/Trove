//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

#if canImport(HealthKit)

import Foundation
import GroveFHIRContract
import GroveHealthKitFHIR
import HealthKit
import TroveAPIClient


extension HealthKitAcquisition {
    /// An omission of one HealthKit sample before the source's native identifier system is attached.
    struct OmissionDraft: Sendable, Equatable {
        let kind: CollectionOmission.Kind
        let stream: HealthKitQueryDefinition.Stream
        let sampleID: UUID
        let start: Date
        let end: Date?
        let reasons: [CollectionOmission.Reason]
        let consentIDs: Set<UUID>

        func omission(recordSystem: String) throws -> CollectionOmission {
            let sourceType: String
            if stream == .workoutRoute {
                sourceType = try HealthKitAcquisition.sampleType(for: stream).identifier
            } else if let identifier = stream.sourceTypeIdentifier {
                sourceType = identifier
            } else {
                throw AcquisitionError.unsupportedDelta
            }
            return try CollectionOmission(
                kind: kind,
                profile: stream.profile.rawValue,
                sourceTypeIdentifier: sourceType,
                recordSystem: recordSystem,
                recordValue: sampleID.uuidString.lowercased(),
                effectiveStart: start,
                effectiveEnd: end,
                reasons: reasons,
                consentIDs: Array(consentIDs)
            )
        }
    }

    /// The omission of a sample the exporter refused, or nil when the stream's policy or the refusal requires blocking.
    /// A refusal that concerns the stream as a whole, its type or Trove's own configuration, never skips a record.
    static func refusalOmission(
        _ error: HealthKitConversionError, sample: HKSample, stream: HealthKitQueryDefinition.Stream, consents: Set<UUID>
    ) throws -> OmissionDraft? {
        guard stream.refusalPolicy == .omitRecord, error.concernsOnlyItsRecord, !consents.isEmpty,
              let reason = reason(error.diagnostic) else {
            return nil
        }
        return OmissionDraft(
            kind: .recordRefused,
            stream: stream,
            sampleID: sample.uuid,
            start: sample.startDate,
            end: effectiveEnd(of: sample, stream: stream),
            reasons: [reason],
            consentIDs: consents
        )
    }

    /// The omission of fields a collected record does not carry, targeted at the consents its payload targets. Each file
    /// of a clinical record that was not carried is one of its reasons, never dropped to fit the reason limits; at most 32
    /// of the exporter's own warnings are kept, in order, while they fit the reasons and bytes the files leave.
    static func fieldOmission(
        _ warnings: [ProducerDiagnostic],
        sample: HKSample,
        stream: HealthKitQueryDefinition.Stream,
        consents: Set<UUID>,
        omittedFiles: [CollectionOmission.Reason] = []
    ) throws -> OmissionDraft? {
        guard !warnings.isEmpty || !omittedFiles.isEmpty, !consents.isEmpty else {
            return nil
        }
        let reasons = try Set(warnings.map { diagnostic in
            guard let reason = reason(diagnostic) else { throw AcquisitionError.unsupportedDelta }
            return reason
        })
        .sorted { ($0.code, $0.location) < ($1.code, $1.location) }
        guard omittedFiles.count < CollectionOmission.maximumReasons else { throw EventDeliveryJournal.JournalError.capacityExceeded }
        var remainingBytes = CollectionOmission.maximumReasonBytes - omittedFiles.reduce(0) { $0 + byteCount(of: $1) }
        var kept: [CollectionOmission.Reason] = []
        for reason in reasons.prefix(min(32, CollectionOmission.maximumReasons - omittedFiles.count)) {
            guard byteCount(of: reason) <= remainingBytes else { break }
            remainingBytes -= byteCount(of: reason)
            kept.append(reason)
        }
        return OmissionDraft(
            kind: .fieldsOmitted,
            stream: stream,
            sampleID: sample.uuid,
            start: sample.startDate,
            end: effectiveEnd(of: sample, stream: stream),
            reasons: kept + omittedFiles,
            consentIDs: consents
        )
    }

    /// Only the registry code and element path are kept; the diagnostic's text can describe the source value.
    private static func reason(_ diagnostic: ProducerDiagnostic) -> CollectionOmission.Reason? {
        var location = ""
        for character in diagnostic.location {
            guard location.utf8.count + String(character).utf8.count <= 256 else { break }
            location.append(character)
        }
        return try? CollectionOmission.Reason(code: diagnostic.code, location: location.isEmpty ? "HKSample" : location)
    }

    private static func byteCount(of reason: CollectionOmission.Reason) -> Int {
        reason.code.utf8.count + reason.location.utf8.count
    }

    private static func effectiveEnd(of sample: HKSample, stream: HealthKitQueryDefinition.Stream) -> Date? {
        stream.profile.permitsEffectiveTime(hasEnd: true) ? sample.endDate : nil
    }
}


extension HealthKitConversionError {
    /// Whether the refusal concerns this one record's content or origin. A refusal of its source type, its graph or
    /// its identity would refuse every record of the stream, so the stream blocks instead of omitting them all.
    var concernsOnlyItsRecord: Bool {
        switch self {
        case .invalidValue, .ecgEvidence, .clinicalRecord, .componentRequiresCorrelation, .sourceApplicationInvalid:
            true
        case .unregisteredSourceType, .intentionallyUnsupported, .notYetConvertible, .platformExclusiveSourceType,
             .exchangeIdentity, .exchangeGraph, .dependency:
            false
        }
    }
}

#endif
