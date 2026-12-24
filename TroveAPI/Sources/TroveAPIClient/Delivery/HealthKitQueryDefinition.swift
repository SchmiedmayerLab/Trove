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


/// An immutable measurement predicate. Points use start dates; intervals use whole-record overlap.
public struct HealthKitQueryDefinition: Sendable, Equatable {
    public enum Kind: String, Codable, Sendable { case live, historical }
    public enum DefinitionError: Error { case invalidDefinition }

    private struct Storage: Codable {
        let adapter: String
        let version: Int
        let stream: Stream
        let kind: Kind
        let start: Date
        let end: Date?
    }

    public let version: Int
    public let kind: Kind
    public let stream: Stream
    public var profile: CollectionObservationProfile { stream.profile }
    public let start: Date
    public let end: Date?

    /// Interval and dual-shape profiles select by whole-record overlap. Other points select by start date.
    public var usesOverlapPredicate: Bool { profile.isInterval || version >= 7 }

    var hasCurrentSemantics: Bool { version == Self.currentVersion(stream) }

    public init(profile: CollectionObservationProfile, kind: Kind, start: Date, end: Date? = nil) throws {
        try self.init(stream: Stream(profile), kind: kind, start: start, end: end)
    }

    public init(stream: Stream, kind: Kind, start: Date, end: Date? = nil) throws {
        try self.init(stream: stream, kind: kind, start: start, end: end, version: Self.currentVersion(stream))
    }

    private init(stream: Stream, kind: Kind, start: Date, end: Date?, version: Int) throws {
        guard Self.validDate(start), end.map(Self.validDate) ?? true,
              kind == .live ? end == nil : end.map({ $0 > start }) == true else { throw DefinitionError.invalidDefinition }
        self.version = version
        self.kind = kind
        self.stream = stream
        self.start = start
        self.end = end
    }

    /// Reject unknown versions, extra fields and noncanonical definitions rather than silently resetting their anchors.
    public init(bytes: Data) throws {
        guard (1...16_384).contains(bytes.count) else { throw DefinitionError.invalidDefinition }
        guard let stored = try? JSONDecoder().decode(Storage.self, from: bytes) else { throw DefinitionError.invalidDefinition }
        guard stored.adapter == "healthkit", stored.version == Self.currentVersion(stored.stream) else {
            throw DefinitionError.invalidDefinition
        }
        try self.init(stream: stored.stream, kind: stored.kind, start: stored.start, end: stored.end, version: stored.version)
        guard try encoded() == bytes else { throw DefinitionError.invalidDefinition }
    }

    private init(unchecked definition: Self, end: Date) {
        version = definition.version
        kind = definition.kind
        stream = definition.stream
        start = definition.start
        self.end = end
    }

    private static func currentVersion(_ stream: Stream) -> Int {
        stream.profile.measurement?.effective == .dateTimeOrPeriod ? 7 : 6
    }

    /// A copy for one read that ends earlier than the stored predicate. It is never encoded.
    func ending(at end: Date) -> Self {
        Self(unchecked: self, end: end)
    }

    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(Storage(adapter: "healthkit", version: version, stream: stream, kind: kind, start: start, end: end))
    }

    public func contains(_ sampleStart: Date, ending sampleEnd: Date? = nil) -> Bool {
        let permittedShape = usesOverlapPredicate ? profile.permitsEffectiveTime(hasEnd: sampleEnd != nil) : sampleEnd == nil
        guard Self.validDate(sampleStart), sampleEnd.map(Self.validDate) ?? true, permittedShape else {
            return false
        }
        return CollectionMeasurementSelection.includes(sampleStart: sampleStart, sampleEnd: sampleEnd, windowStart: start, windowEnd: end)
    }
}


extension HealthKitQueryDefinition {
    static func validDate(_ date: Date) -> Bool {
        (-62_135_596_800...253_402_300_799).contains(date.timeIntervalSince1970)
    }
}


extension HealthKitQueryDefinition {
    /// Independent anchored streams.
    public struct Stream: RawRepresentable, Codable, CaseIterable, Hashable, Sendable {
        public static let heartRate = Self("heartRate", profile: .heartRate, sourceTypeIdentifier: "HKQuantityTypeIdentifierHeartRate")
        public static let bodyWeight = Self("bodyWeight", profile: .bodyWeight, sourceTypeIdentifier: "HKQuantityTypeIdentifierBodyMass")
        public static let sleepStage = Self("sleepStage", profile: .sleepStage, sourceTypeIdentifier: "HKCategoryTypeIdentifierSleepAnalysis")
        public static let workout = Self("workout", profile: .workout, sourceTypeIdentifier: "HKWorkoutTypeIdentifier")
        public static let workoutRoute = Self("workoutRoute", profile: .workout, sourceTypeIdentifier: "HKWorkoutTypeIdentifier")

        public static let allCases: [Self] = {
            let streams = CollectionObservationProfile.allCases.flatMap { profile -> [Self] in
                guard ![.heartRate, .bodyWeight, .sleepStage, .workout, .onWrist].contains(profile) else {
                    return []
                }
                return profile.nativeSources.map {
                    Self($0.sourceTypeIdentifier, profile: profile, sourceTypeIdentifier: $0.sourceTypeIdentifier)
                }
            }
            return [.heartRate, .bodyWeight, .sleepStage, .workout, .workoutRoute] + streams
        }()

        public let rawValue: String
        public let profile: CollectionObservationProfile
        /// The source type an accepted requirement names for this stream. Routes are requested with their workout.
        public let sourceTypeIdentifier: String

        public var timeBasis: CollectionTimeBasis {
            .required(profile: profile.rawValue, sourceTypeIdentifier: sourceTypeIdentifier)
        }

        /// Measurement samples are skipped with an omission entry. A clinical record or CDA document is carried as its
        /// unchanged source bytes and cannot be carried in part, so a refused document blocks its stream and stays
        /// in HealthKit for a later build to read from the same anchor.
        public var refusalPolicy: CollectionRefusalPolicy {
            timeBasis == .measurementTime ? .omitRecord : .block
        }

        /// The route toggle authorizes a workout companion; documents have their own source-bound profile scope.
        public var recordingProfile: String {
            self == .workoutRoute ? CollectionObservationProfile.healthKitRecording.rawValue : profile.rawValue
        }

        private init(_ rawValue: String, profile: CollectionObservationProfile, sourceTypeIdentifier: String) {
            self.rawValue = rawValue
            self.profile = profile
            self.sourceTypeIdentifier = sourceTypeIdentifier
        }

        public init?(rawValue: String) {
            guard let value = Self.allCases.first(where: { $0.rawValue == rawValue }) else {
                    return nil
                }
            self = value
        }

        public init(_ profile: CollectionObservationProfile, sourceTypeIdentifier: String? = nil) throws {
            let matches = Self.allCases.filter { stream in
                stream.profile == profile && stream != .workoutRoute
                    && (sourceTypeIdentifier.map { $0 == stream.sourceTypeIdentifier } ?? true)
            }
            guard matches.count == 1, let value = matches.first else { throw DefinitionError.invalidDefinition }
            self = value
        }

        public init(from decoder: any Decoder) throws {
            let container = try decoder.singleValueContainer()
            let rawValue = try container.decode(String.self)
            guard let value = Self(rawValue: rawValue) else {
                throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unsupported HealthKit stream")
            }
            self = value
        }

        public func encode(to encoder: any Encoder) throws {
            var container = encoder.singleValueContainer()
            try container.encode(rawValue)
        }

        func includes(_ requirement: Components.Schemas.CollectionPlanRequirement) -> Bool {
            requirement.sourceKind == .participantApp && requirement.profile == profile.rawValue
                && requirement.sourceTypeIdentifier == sourceTypeIdentifier
                && (requirement.timeBasis ?? .measurementTime) == timeBasis
                && (self != .workoutRoute || requirement.includeWorkoutRoutes == true)
        }
    }
}
