// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import GroveFHIRContract
import GroveHealthKit
import TroveAPITypes


extension CollectionOmissionEntry {
    var requiresWorkoutRoute: Bool {
        profile == CollectionObservationProfile.workout.rawValue && sourceTypeIdentifier == SampleType.workoutRoute.hkSampleType.identifier
    }

    var omissionUUIDVersion: UInt8 { omissionID.uuid.6 >> 4 }

    private func supportsHealthKitDiagnostic(_ reason: Reason, profile: CollectionObservationProfile) -> Bool {
        guard let rule = ExchangeGraphRule(rawValue: reason.code) else {
            return false
        }
        switch kind {
        case .fieldsOmitted:
            return supportsFieldOmission(rule, at: reason.location, profile: profile)
        case .recordRefused:
            return supportsRecordRefusal(rule, at: reason.location, profile: profile)
        }
    }

    private func supportsFieldOmission(_ rule: ExchangeGraphRule, at location: String, profile: CollectionObservationProfile) -> Bool {
        switch (rule, location) {
        case (.mobileOmissionUnmodeledMetadata, "HKSample.metadata"):
            return true
        case (.mobileOmissionUnmodeledMetadata, "HKAttachment.metadata"):
            return timeBasis == .clinicalRecordDownload
        case (.mobileInputRecordingPayloadTooLarge, _), (.mobileInputEmptyRecordingSeries, _):
            // A clinical record kept without one of its stored files names that file and why it was left out.
            return timeBasis == .clinicalRecordDownload && Self.isAttachmentLocation(location)
        case (.mobileOmissionRecordingMethod, "Observation.extension"):
            return profile == .bloodPressure
        case (.mobileOmissionSourceOffset, "Observation.effectiveDateTime"):
            return !requiresWorkoutRoute && !profile.isDocument
                && profile.permitsEffectiveTime(hasEnd: false)
        case (.mobileOmissionSourceOffset, "Observation.effectivePeriod.start"),
             (.mobileOmissionSourceOffset, "Observation.effectivePeriod.end"):
            return !requiresWorkoutRoute && !profile.isDocument
                && profile.permitsEffectiveTime(hasEnd: true)
        default:
            return false
        }
    }

    private func supportsRecordRefusal(_ rule: ExchangeGraphRule, at location: String, profile: CollectionObservationProfile) -> Bool {
        let recording = requiresWorkoutRoute || profile == .healthKitRecording
        switch (rule, location) {
        case (.healthkitInputEcgEvidence, "HKElectrocardiogram"):
            return profile == .electrocardiogram
        case (.healthkitInputSourceApplicationInvalid, "HKSourceRevision.source.bundleIdentifier"):
            return true
        case (.mobileInputValueShapeInvalid, "HKSample.value"),
             (.mobileInputEffectivePeriodInvalid, "HKSample.startDate"):
            return profile != .electrocardiogram
        case (.mobileInputValueOutsideDomain, "HKSample.value"):
            let measurement = profile.measurement
            return !recording && profile != .electrocardiogram
                && (measurement?.quantity != nil || measurement?.components.contains { $0.quantity != nil } == true
                    || profile == .food || profile == .workout)
        case (.mobileInputUnsupportedSourceValue, "HKSample.value"):
            return sourceTypeIdentifier.hasPrefix("HKCategoryTypeIdentifier") || profile == .audiogram
        case (.mobileInputRequiredComponentMissing, _):
            return profile == .bloodPressure && profile.measurement?.components.contains {
                location == "HKCorrelation.objects[\($0.id)]"
            } == true
        case (.mobileInputRequiredMetadataMissing, "HKWorkout.workoutActivities.endDate"):
            return profile == .workout && !requiresWorkoutRoute
        case (.mobileInputEmptyRecordingSeries, "HKSample"),
             (.mobileInputRecordingPayloadTooLarge, "HKSample"):
            return recording
        default:
            return false
        }
    }

    func validateNativeIdentity(sourceID: UUID) throws {
        guard omissionID.uuid.8 & 0xc0 == 0x80, omissionUUIDVersion == 4 || omissionUUIDVersion == 8 else {
            throw ServerError.conflict("Unsupported native omission identity")
        }
        guard omissionUUIDVersion == 8 else {
            return
        }
        let record = Components.Schemas.CollectionOmissionRecord(
            kind: kind == .recordRefused ? .recordRefused : .fieldsOmitted,
            profile: profile,
            sourceTypeIdentifier: sourceTypeIdentifier,
            sourceRecord: .init(system: recordSystem, value: recordValue),
            effectiveStart: effectiveStart,
            effectiveEnd: effectiveEnd,
            reasons: reasons.map { .init(code: $0.code, location: $0.location) }
        )
        guard try record.deterministicNativeID(sourceID: sourceID) == omissionID else {
            throw ServerError.conflict("Native omission identity does not match its evidence")
        }
    }

    /// HealthKit is the native producer of omissions. Derive its record system from the assigned store.
    func validateNativeSource(_ source: SourceBinding) throws {
        guard source.repositoryKind == .healthKit,
              let profile = CollectionObservationProfile(rawValue: profile),
              requiresWorkoutRoute || profile.nativeSources.contains(where: { $0.sourceTypeIdentifier == sourceTypeIdentifier }),
              kind != .recordRefused || timeBasis == .measurementTime,
              let recordID = UUID(uuidString: recordValue), recordID.uuidString.lowercased() == recordValue else {
            throw ServerError.forbidden("Omission does not match the registered native source")
        }
        let namespace = try Components.Schemas.ParticipantSource(source).nativeRecordIdentifierSystem().rawValue
        guard recordSystem.utf8.elementsEqual(namespace.utf8) else {
            throw ServerError.forbidden("Omission does not match the registered native source")
        }
        guard kind != .recordRefused || reasons.count == 1,
              reasons.allSatisfy({ supportsHealthKitDiagnostic($0, profile: profile) }) else {
            throw ServerError.badRequest("Unsupported native omission diagnostic")
        }
    }
}


extension CollectionOmissionEntry {
    /// `HKAttachment[<identifier>]`, the lowercase canonical identifier of the file HealthKit stores with a record.
    static func isAttachmentLocation(_ location: String) -> Bool {
        guard location.hasPrefix("HKAttachment["), location.hasSuffix("]") else {
            return false
        }
        let identifier = String(location.dropFirst("HKAttachment[".count).dropLast())
        return UUID(uuidString: identifier)?.uuidString.lowercased() == identifier
    }
}
