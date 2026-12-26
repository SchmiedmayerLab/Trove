//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import TroveAPITypes


/// The participant app reads a sensor only while every output it produces together is requested.
/// A study that requests one of them alone would receive nothing from this sensor, and with different windows it would
/// receive data only where they overlap.
enum SensorCompanionCheck {
    static func diagnostics(_ requirements: [CollectionRequirement]) -> [ValidationDiagnostic] {
        requirements.enumerated().flatMap { index, requirement -> [ValidationDiagnostic] in
            guard requirement.sourceKind == .participantApp else {
                return []
            }
            let source = requirement.sourceTypeIdentifier
            let selected = Set(requirements.filter { $0.sourceKind == .participantApp && $0.sourceTypeIdentifier == source }.map(\.profile))
            let missing = SensorKitCollectionCapabilities.outputs(for: source).map(\.profile).filter { !selected.contains($0) }
            return missing.map { profile in
                missingCompanion(profile, of: requirement, at: index)
            } + requirements.enumerated().compactMap { later, companion in
                guard later > index, companion.sourceKind == .participantApp, companion.sourceTypeIdentifier == source,
                      selected.count > 1, companion.measurementWindow != requirement.measurementWindow else {
                    return nil
                }
                return differentWindows(requirement, companion, at: index)
            }
        }
    }

    private static func missingCompanion(_ profile: String, of requirement: CollectionRequirement, at index: Int) -> ValidationDiagnostic {
        let source = requirement.sourceTypeIdentifier
        let output = title(requirement.profile, source: source), companion = title(profile, source: source)
        return .trove(
            "sensor-companion-missing",
            path: "collectionRequirements[\(index)]",
            message: "The app collects \"\(output)\" only together with \"\(companion)\", which this study does not request.",
            nextAction: "Select \"\(companion)\" as well, or remove \"\(output)\"."
        )
    }

    private static func differentWindows(
        _ requirement: CollectionRequirement, _ companion: CollectionRequirement, at index: Int
    ) -> ValidationDiagnostic {
        let source = requirement.sourceTypeIdentifier
        let output = title(requirement.profile, source: source), other = title(companion.profile, source: source)
        return .trove(
            "sensor-companion-window",
            path: "collectionRequirements[\(index)]",
            message: "The app collects \"\(output)\" (\(describe(requirement))) only together with \"\(other)\" (\(describe(companion))), "
                + "so this study would receive data only where both windows overlap.",
            nextAction: "Give \"\(output)\" and \"\(other)\" the same measurement window."
        )
    }

    private static func describe(_ requirement: CollectionRequirement) -> String {
        let lines = (try? CollectionScopePresentation.bounds(requirement.measurementWindow, german: false, timeBasis: .measurementTime)) ?? []
        return lines.map { $0.hasPrefix("- ") ? String($0.dropFirst(2)) : $0 }.joined(separator: "; ")
    }

    private static func title(_ profile: String, source: String) -> String {
        (try? CollectionScopePresentation.displayName(profile, german: false, sourceTypeIdentifier: source)) ?? profile
    }
}
