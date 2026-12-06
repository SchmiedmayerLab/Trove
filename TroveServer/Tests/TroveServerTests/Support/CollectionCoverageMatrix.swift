// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import GroveFHIRContract
import GroveProviderFHIR
import GroveSensorKitFHIR
import TroveAPITypes
@testable import TroveServer


/// Coverage of every row in the pinned Grove HealthKit, SensorKit and provider inventories.
///
/// Collected outputs are computed from the capabilities the server and apps enable. Rows that are not
/// collected carry an explicit owner; the notes below are the only hand-maintained input and are checked
/// against the computed facts so they cannot describe a row that is collected or missing from the inventory.
enum CollectionCoverageMatrix {
    enum Coverage: String, CaseIterable, Sendable {
        case full = "Full"
        case partial = "Partial"
        case notCollected = "Not collected"
        case blocked = "Blocked"
        case unavailable = "Unavailable"
        case intentionallyUnsupported = "Intentionally unsupported"
        case notAdmitted = "Not admitted"

        var definition: String {
            switch self {
            case .full: "Trove collects every output the guide admits for the row."
            case .partial: "Trove collects some of the row's admitted outputs; the owner tracks the rest."
            case .notCollected: "The guide admits the row and Trove does not collect it; the owner is a Trove issue."
            case .blocked: "Collection depends on a change outside Trove, which the detail names and the owner issue tracks."
            case .unavailable: "The platform or provider does not offer the source to Trove on supported systems."
            case .intentionallyUnsupported: "The guide refuses the source by design."
            case .notAdmitted: "The guide admits no output for the source; the guide tracks the mapping."
            }
        }

        var requiresOwner: Bool {
            self == .partial || self == .notCollected || self == .blocked
        }

        var isCollected: Bool {
            self == .full || self == .partial
        }
    }

    enum Family: String, CaseIterable, Sendable {
        case healthKit = "HealthKit"
        case sensorKit = "SensorKit"
        case provider = "Connected providers"
    }

    enum Owner: Equatable, Sendable {
        case trove(Int)
        case grove(Int)

        var markdown: String {
            switch self {
            case .trove(let number): "[Trove #\(number)](https://github.com/SchmiedmayerLab/Trove/issues/\(number))"
            case .grove(let number): "[Grove #\(number)](https://github.com/SchmiedmayerLab/Grove/issues/\(number))"
            }
        }
    }

    struct Row: Sendable {
        let family: Family
        let source: String
        let coverage: Coverage
        /// Output profiles Trove collects for this row.
        let collected: [String]
        let owner: Owner?
        let detail: String?
    }

    struct Note: Sendable {
        /// The coverage of a row that is not fully collected, or `nil` for a detail on a fully collected row.
        let coverage: Coverage?
        let owner: Owner?
        let detail: String
    }

    struct InconsistentNote: Error, CustomStringConvertible {
        let description: String
    }

    /// The computed facts of one inventory row before its note applies.
    private struct Computed {
        let family: Family
        let source: String
        /// `nil` when the guide admits the row and Trove collects none of it.
        let coverage: Coverage?
        let collected: [String]
        let detail: String?
    }

    // MARK: Hand-maintained notes

    private static let characteristic = Note(
        coverage: .notCollected,
        owner: .trove(148),
        detail: "A characteristic describes the account, not a sample; the pinned Grove converter does not convert it."
    )

    private static let noConversionRule = Note(
        coverage: .blocked,
        owner: .grove(209),
        detail: "The pinned Grove HealthKit converter has no conversion rule for this type."
    )

    static let healthKitNotes: [String: Note] = [
        "HKCharacteristicTypeIdentifierBiologicalSex": characteristic,
        "HKCharacteristicTypeIdentifierBloodType": characteristic,
        "HKCharacteristicTypeIdentifierDateOfBirth": characteristic,
        "HKCharacteristicTypeIdentifierFitzpatrickSkinType": characteristic,
        "HKCharacteristicTypeIdentifierWheelchairUse": characteristic,
        "HKDataTypeUserAnnotatedMedicationConcept": noConversionRule,
        "HKMedicationDoseEventTypeIdentifierMedicationDoseEvent": noConversionRule,
        "HKVisionPrescriptionTypeIdentifier": noConversionRule
    ]

    private static let remainingSensor = Note(coverage: .notCollected, owner: .trove(158), detail: "")

    private static let structuredOnly = Note(
        coverage: .partial,
        owner: .trove(158),
        detail: "Trove collects the structured observation but not the sensor recording document."
    )

    static let sensorKitNotes: [String: Note] = [
        "SRSensor.faceMetrics": remainingSensor,
        "SRSensor.keyboardMetrics": remainingSensor,
        "SRSensor.mediaEvents": remainingSensor,
        "SRSensor.odometer": remainingSensor,
        "SRSensor.rotationRate": remainingSensor,
        "SRSensor.siriSpeechMetrics": remainingSensor,
        "SRSensor.telephonySpeechMetrics": remainingSensor,
        "SRSensor.messagesUsageReport": structuredOnly,
        "SRSensor.onWristState": structuredOnly,
        "SRSensor.phoneUsageReport": structuredOnly,
        "SRSensor.visits": structuredOnly
    ]

    // MARK: Computed rows

    static func rows() throws -> [Row] {
        try healthKitRows() + sensorKitRows() + providerRows()
    }

    private static func healthKitRows() throws -> [Row] {
        let capabilities = try NativeCollectionCapabilities.values().filter { $0.repositoryKind == .healthkit }
        let routes = capabilities.filter(\.supportsWorkoutRoutes).map(\.profile)
        let rows = try FHIRMeasurementCatalog.healthKitSources.map { source in
            // A route is collected under its workout requirement's separate route setting.
            let collected = source.sourceTypeIdentifier == "HKWorkoutRouteTypeIdentifier"
                ? routes
                : capabilities.filter { $0.sourceTypeIdentifier == source.sourceTypeIdentifier }.map(\.profile)
            // The guide's profiles for a HealthKit row are alternatives, so any collected output covers the row.
            let coverage: Coverage? = switch source.guideStatus {
            case .intentionallyUnsupported: .intentionallyUnsupported
            case .supported, .platformExclusive: collected.isEmpty ? nil : .full
            }
            return try row(
                Computed(family: .healthKit, source: source.sourceTypeIdentifier, coverage: coverage, collected: collected, detail: nil),
                note: healthKitNotes[source.sourceTypeIdentifier]
            )
        }
        try requireKnown(healthKitNotes.keys, in: rows)
        return rows
    }

    private static func sensorKitRows() throws -> [Row] {
        let capabilities = try NativeCollectionCapabilities.values().filter { $0.repositoryKind == .sensorkit }
        let rows = try SensorKitCatalog.current.entries.map { entry in
            let collected = capabilities.filter { $0.sourceTypeIdentifier == entry.sourceToken }.map(\.profile)
            guard collected.allSatisfy((entry.structuredProfiles + entry.rawProfiles).contains) else {
                throw InconsistentNote(description: "\(entry.sourceToken) collects an output the guide does not admit")
            }
            // Each of the structured and the recording outputs lists alternative profiles, a generic and a SensorKit one.
            let missesAnOutput = [entry.structuredProfiles, entry.rawProfiles].contains { profiles in
                !profiles.isEmpty && !profiles.contains(where: collected.contains)
            }
            let coverage: Coverage? = switch entry.status {
            case .intentionallyUnsupported: .intentionallyUnsupported
            case .deferred, .unmodeled: .notAdmitted
            case .supported, .mappedStandard, .platformExclusive:
                collected.isEmpty ? nil : missesAnOutput ? .partial : .full
            }
            return try row(
                Computed(
                    family: .sensorKit,
                    source: entry.sourceToken,
                    coverage: coverage,
                    collected: collected,
                    detail: "SensorKit offers this sensor from iOS \(entry.minimumIOS)."
                ),
                note: sensorKitNotes[entry.sourceToken]
            )
        }
        try requireKnown(sensorKitNotes.keys, in: rows)
        return rows
    }
}


extension CollectionCoverageMatrix {
    /// Provider rows follow from Grove's conversion support and the acquisition clients the server runs.
    private static func providerRows() throws -> [Row] {
        let acquired: [ProviderCapabilities.Provider: Set<String>] = [.withings: WithingsMeasurementClient.qualifiedSourceTokens]
        return ProviderCapabilities.Provider.allCases.flatMap { provider in
            let sources = ProviderCapabilities.sources(for: provider)
            let tokens = acquired[provider, default: []]
            return sources.map { source in
                let name = "\(provider.rawValue) `\(source.token)`"
                // A member of an acquired atomic measure group, such as one blood-pressure value, is collected only
                // inside that group; Grove refuses the member alone.
                if source.conversionSupport == .requiresSourceEvidence,
                   let group = sources.first(where: { tokens.contains($0.token) && isMember(source.token, of: $0.token) }) {
                    return Row(
                        family: .provider,
                        source: name,
                        coverage: .full,
                        collected: profiles(group),
                        owner: nil,
                        detail: "Collected only inside `\(group.token)`; the pinned Grove provider converter refuses this value alone."
                    )
                }
                let (coverage, note) = providerCoverage(source, isAcquired: tokens.contains(source.token))
                return Row(
                    family: .provider,
                    source: name,
                    coverage: coverage,
                    collected: coverage.isCollected ? profiles(source) : [],
                    owner: note.owner,
                    detail: note.detail
                )
            }
        }
    }

    private static func profiles(_ source: ProviderCapabilities.Source) -> [String] {
        source.outputProfiles.compactMap { $0.value?.url.absoluteString }
    }

    /// Whether `getmeas:9` names one measure type of the group token `getmeas:9+10`.
    private static func isMember(_ token: String, of group: String) -> Bool {
        let (prefix, member) = (token.prefix { $0 != ":" }, token.drop { $0 != ":" }.dropFirst())
        let (groupPrefix, members) = (group.prefix { $0 != ":" }, group.drop { $0 != ":" }.dropFirst().split(separator: "+"))
        return prefix == groupPrefix && members.count > 1 && members.contains(member)
    }

    private static func providerCoverage(_ source: ProviderCapabilities.Source, isAcquired: Bool) -> (Coverage, Note) {
        let status = Note(coverage: nil, owner: nil, detail: "Guide status `\(source.guideStatus.rawValue)`.")
        switch source.conversionSupport {
        case .notAdmitted where source.guideStatus == .intentionallyUnsupported:
            return (.intentionallyUnsupported, status)
        case .notAdmitted:
            return (.notAdmitted, status)
        case .notYetImplemented:
            return (.blocked, Note(coverage: nil, owner: .grove(86), detail: "The pinned Grove provider converter does not convert this source."))
        case .requiresSourceEvidence:
            return (.blocked, Note(
                coverage: nil, owner: .grove(86), detail: "The pinned Grove provider converter requires source evidence that this row lacks."
            ))
        case .structured where isAcquired:
            return (.full, Note(coverage: nil, owner: nil, detail: "The server fetches this source for approved registrations."))
        case .structured, .nativeRecording:
            return (.notCollected, Note(
                coverage: nil, owner: .trove(63), detail: "Grove converts this source; the server has no acquisition client for it."
            ))
        }
    }

    private static func row(_ computed: Computed, note: Note?) throws -> Row {
        let coverage: Coverage
        switch (computed.coverage, note?.coverage) {
        case (.some(let value), .none):
            coverage = value
        case (.some(.partial), .some(.partial)):
            coverage = .partial
        case (.none, .some(let value)) where !value.isCollected:
            coverage = value
        case (.none, .none):
            throw InconsistentNote(description: "\(computed.source) is admitted, not collected and has no note")
        default:
            throw InconsistentNote(description: "\(computed.source) has a note that contradicts its computed coverage")
        }
        if coverage.requiresOwner, note?.owner == nil {
            throw InconsistentNote(description: "\(computed.source) needs an owner")
        }
        let detail = [note?.detail, computed.detail].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " ")
        return Row(
            family: computed.family,
            source: computed.source,
            coverage: coverage,
            collected: computed.collected,
            owner: note?.owner,
            detail: detail.isEmpty ? nil : detail
        )
    }

    private static func requireKnown(_ notes: Dictionary<String, Note>.Keys, in rows: [Row]) throws {
        let sources = Set(rows.map(\.source))
        if let stale = notes.sorted().first(where: { !sources.contains($0) }) {
            throw InconsistentNote(description: "\(stale) is not in the pinned inventory")
        }
    }
}
