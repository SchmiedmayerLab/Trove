//
// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import GroveProviderFHIR
import TroveAPITypes


/// Checks the published archive format before caching it. Collection admission uses server-owned consent and scope.
struct PublicationCollectionPolicy: Decodable {
    private typealias PolicySchema = Components.Schemas

    private struct Requirement: Decodable {
        enum SourceKind: String, Decodable {
            case participantApp = "participant-app"
            case serverWorker = "server-worker"
        }

        enum Level: String, Decodable {
            case required, optional
        }

        struct Identity: Hashable {
            let profile: String
            let sourceKind: SourceKind
            let providerRegistrationID: UUID?
            let sourceTypeIdentifier: String?
        }

        let profile: String
        let sourceKind: SourceKind
        let providerRegistrationID: UUID?
        let sourceTypeIdentifier: String?
        let includeWorkoutRoutes: Bool
        let measurementWindow: PolicySchema.CollectionMeasurementWindow?
        let requirement: Level?
        let timeBasis: CollectionTimeBasis?

        var identity: Identity {
            .init(
                profile: profile,
                sourceKind: sourceKind,
                providerRegistrationID: providerRegistrationID,
                sourceTypeIdentifier: sourceTypeIdentifier
            )
        }

        func isValid(available: Bool) -> Bool {
            guard let profile = CollectionObservationProfile(rawValue: profile),
                  (sourceKind == .serverWorker) == (providerRegistrationID != nil),
                  !includeWorkoutRoutes || (sourceKind == .participantApp && profile == .workout),
                  CollectionTimeBasis.accepts(timeBasis, profile: profile.rawValue, sourceTypeIdentifier: sourceTypeIdentifier),
                  measurementWindow.map(PublicationCollectionPolicy.validWindow) ?? true else {
                return false
            }
            let validSourceToken = sourceTypeIdentifier.map { (1...256).contains($0.utf8.count) } ?? false
            switch sourceKind {
            case .participantApp:
                let supported = profile.permitsNativeSource(sourceTypeIdentifier)
                return available ? supported : !supported && validSourceToken
            case .serverWorker:
                guard let sourceTypeIdentifier, validSourceToken else {
                    return false
                }
                return !available || workerProfilesBySource[sourceTypeIdentifier]?.contains(profile.rawValue) == true
            }
        }
    }

    // The publisher currently configures only the Withings numeric measurement worker.
    // A matching capability says nothing about the deployment's registration or approval.
    private static let workerProfilesBySource: [String: Set<String>] = Dictionary(
        uniqueKeysWithValues: ProviderCapabilities.sources(for: .withings).compactMap { source in
            guard source.conversionSupport == .structured, source.effective != nil, source.token.hasPrefix("getmeas:") else {
                return nil
            }
            return (source.token, Set(source.outputProfiles.compactMap { $0.value?.url.absoluteString }))
        }
    )

    static let filename = "collection-policy.json"

    private let schemaVersion: Int
    private let studyID: UUID
    private let revision: UInt
    private let contractVersion: String
    private let contractRevision: String
    private let valueShape: String
    private let collectionWindow: String
    private let enrollmentPeriod: PolicySchema.EnrollmentPeriod
    private let requirements: [Requirement]
    private let receivesDeviceUnitIdentifiers: Bool
    // Version 6 can omit this list. The version 7 publisher always writes it.
    // swiftlint:disable:next discouraged_optional_collection
    private let unavailableRequirements: [Requirement]?

    private var hasSupportedRequirements: Bool {
        let unavailable = unavailableRequirements ?? []
        let all = requirements + unavailable
        guard all.count <= CollectionObservationProfile.maximumRequirements, Set(all.map(\.identity)).count == all.count,
              requirements.allSatisfy({ $0.isValid(available: true) }),
              unavailable.allSatisfy({ $0.isValid(available: false) && $0.requirement == .optional }) else {
            return false
        }
        switch schemaVersion {
        case 6:
            return unavailable.isEmpty && requirements.allSatisfy { $0.requirement != .optional }
        case 7:
            return unavailableRequirements != nil && requirements.allSatisfy { $0.requirement != nil }
        default:
            return false
        }
    }

    // Preserve the publisher's identifier across devices with different time-zone databases.
    // Calendar resolution is where local time-zone support is required.
    private static func validTimeZone(_ value: String) -> Bool {
        guard (1...128).contains(value.utf8.count) else {
            return false
        }
        return value.utf8.split(separator: 0x2f, omittingEmptySubsequences: false).allSatisfy { component in
            guard let first = component.first, isASCIILetter(first) else {
                return false
            }
            return component.allSatisfy { isASCIILetter($0) || (48...57).contains($0) || [0x2b, 0x2d, 0x2e, 0x5f].contains($0) }
        }
    }

    private static func isASCIILetter(_ byte: UInt8) -> Bool {
        (65...90).contains(byte) || (97...122).contains(byte)
    }

    private static func validDuration(_ duration: PolicySchema.DateComponents) -> Bool {
        let (years, months, days) = (duration.year ?? 0, duration.month ?? 0, duration.day ?? 0)
        return (0...9998).contains(years) && (0...119_988).contains(months) && (0...3_652_058).contains(days)
            && (years > 0 || months > 0 || days > 0)
    }

    private static func validWindow(_ window: PolicySchema.CollectionMeasurementWindow) -> Bool {
        guard validTimeZone(window.timeZone) else {
            return false
        }
        switch window.start {
        case .none, .oldestSample: return true
        case .last(let relative): return validDuration(relative.components)
        case .absolute(let absolute): return window.end.map { $0 > absolute.date } ?? true
        }
    }

    static func validate(at url: URL, acknowledgment: StudyBundleStore.Acknowledgment) throws {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let value = try decoder.singleValueContainer().decode(String.self)
            let date = try TroveDateTranscoder().decode(value)
            guard (-62_135_596_800...253_402_300_799).contains(date.timeIntervalSince1970) else {
                throw StudyBundleStore.StoreError.invalidArchive
            }
            return date
        }
        let bytes = try Data(contentsOf: url)
        guard let policy = try? decoder.decode(Self.self, from: bytes),
              // TroveServer's FHIRValidationClient pins this edition and source revision together.
              policy.contractVersion == "0.9.0", policy.contractRevision == "805da4180ac1c42e8d5383a0e74d0f1e91a62a83",
              policy.valueShape == "profiled-observation", policy.collectionWindow == "retained-measurement-window",
              validTimeZone(policy.enrollmentPeriod.timeZone),
              policy.enrollmentPeriod.duration.map(validDuration) ?? true,
              policy.hasSupportedRequirements else {
            throw StudyBundleStore.StoreError.invalidArchive
        }
        guard policy.studyID == acknowledgment.studyID, policy.revision == acknowledgment.revision else {
            throw StudyBundleStore.StoreError.bundleIdentityMismatch
        }
    }
}
