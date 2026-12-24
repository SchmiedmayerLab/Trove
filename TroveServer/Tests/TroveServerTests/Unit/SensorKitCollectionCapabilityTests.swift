// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import Testing
import TroveAPITypes
@testable import TroveServer


struct SensorKitCollectionCapabilityTests {
    @Test
    func sensorCapabilitiesExposeOnlyImplementedExactScopesWithConsentTranslations() throws {
        let values = try NativeCollectionCapabilities.values().filter { $0.repositoryKind == .sensorkit }
        #expect(values.count == 21)
        #expect(values.filter { $0.isOriginalRecording == true }.count == 11)
        for value in values {
            let outputs = SensorKitCollectionCapabilities.outputs(for: value.sourceTypeIdentifier)
            let output = try #require(outputs.first { $0.profile == value.profile })
            #expect(!value.supportsWorkoutRoutes && value.isOriginalRecording == output.isRecording)
            #expect(value.requiredCompanionProfiles == output.requiredCompanionProfiles)
            #expect(value.effectiveTime == (output.effective == .period ? .interval : .pointOrInterval))
            for german in [false, true] {
                let title = try CollectionScopePresentation.displayName(
                    value.profile, german: german, sourceTypeIdentifier: value.sourceTypeIdentifier
                )
                #expect(!title.isEmpty && title != value.profile && title != value.sourceTypeIdentifier)
                #expect(title == (german ? value.displayNameGerman : value.displayNameEnglish))
                let requirement = CollectionRequirement(
                    profile: value.profile, sourceKind: .participantApp, sourceTypeIdentifier: value.sourceTypeIdentifier
                )
                let text = try CollectionScopePresentation.markdown(requirements: [requirement], locale: german ? "de" : "en")
                #expect(text.contains(title) && !text.contains("HealthKit") && !text.contains("UUID"))
            }
        }
    }
    @Test
    func aSensorOutputWithoutItsCompanionBlocksPublication() {
        for source in SensorKitCollectionCapabilities.sources {
            let requirements = SensorKitCollectionCapabilities.outputs(for: source.sourceToken).map { output in
                CollectionRequirement(profile: output.profile, sourceKind: .participantApp, sourceTypeIdentifier: source.sourceToken)
            }
            #expect(SensorCompanionCheck.diagnostics(requirements).isEmpty)
            for requirement in requirements where requirements.count > 1 {
                let findings = SensorCompanionCheck.diagnostics([requirement])
                #expect(findings.map(\.rule) == ["sensor-companion-missing"] && findings.first?.severity == .error)
                #expect(findings.first?.path == "collectionRequirements[0]" && findings.first?.nextAction?.isEmpty == false)
            }
        }
        #expect(SensorKitCollectionCapabilities.sources.contains { SensorKitCollectionCapabilities.outputs(for: $0.sourceToken).count == 2 })
    }

    /// The outputs of another sensor do not complete a pair, although every recording has the same profile.
    @Test
    func theRecordingOfAnotherSensorIsNoCompanion() throws {
        let pairs = SensorKitCollectionCapabilities.sources.map(\.sourceToken).filter { SensorKitCollectionCapabilities.outputs(for: $0).count == 2 }
        try #require(pairs.count > 1)
        let requirements = try [(pairs[0], false), (pairs[1], true)].map { source, isRecording in
            let output = try #require(SensorKitCollectionCapabilities.outputs(for: source).first { $0.isRecording == isRecording })
            return CollectionRequirement(profile: output.profile, sourceKind: .participantApp, sourceTypeIdentifier: source)
        }
        #expect(SensorCompanionCheck.diagnostics(requirements).map(\.path) == ["collectionRequirements[0]", "collectionRequirements[1]"])
    }
    @Test
    func jointSensorOutputsWithDifferentWindowsBlockPublication() throws {
        let source = try #require(SensorKitCollectionCapabilities.sources.map(\.sourceToken).first {
            SensorKitCollectionCapabilities.outputs(for: $0).count == 2
        })
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let windows: [CollectionMeasurementWindow?] = [
            nil, .init(calendar: .gregorian, timeZone: "UTC", start: .absolute(.init(_type: .absolute, date: start)), end: start + 86_400)
        ]
        let requirements = zip(SensorKitCollectionCapabilities.outputs(for: source), windows).map { output, window in
            CollectionRequirement(profile: output.profile, sourceKind: .participantApp, measurementWindow: window, sourceTypeIdentifier: source)
        }
        let findings = SensorCompanionCheck.diagnostics(requirements)
        #expect(findings.map(\.rule) == ["sensor-companion-window"] && findings.first?.severity == .error)
        #expect(findings.first?.message.contains("Measurements from acceptance of this study revision") == true)
        #expect(findings.first?.message.contains("Measurements before (exclusive): ") == true)
        let same = requirements.map {
            CollectionRequirement(profile: $0.profile, sourceKind: .participantApp, measurementWindow: windows[1], sourceTypeIdentifier: source)
        }
        #expect(SensorCompanionCheck.diagnostics(same).isEmpty)
    }
}
