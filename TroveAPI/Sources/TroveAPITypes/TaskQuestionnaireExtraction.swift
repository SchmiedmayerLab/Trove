// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import GroveFHIRContract
import ModelsR4


/// Checks whether the pinned Questionnaire declares extraction that Grove can attempt.
/// Answer values, writer context and clinical admission are checked separately against the retained pair.
public enum TaskQuestionnaireExtraction {
    private enum Unsupported: Error {
        case declaration
    }

    private enum Marking {
        case none, observation, component
    }

    private static let observationExtractURL = "http://hl7.org/fhir/uv/sdc/StructureDefinition/sdc-questionnaire-observationExtract"

    // At the pinned Grove revision these canonical families are exactly the extractor's Mobile and HealthKit catalogs.
    // Filtering preserves the extractor's catalog order and excludes standalone BMI and provider-only definitions.
    private static let measurements = FHIRMeasurementCatalog.measurements.filter { measurement in
        guard let profile = measurement.profile.value?.url.absoluteString else {
            return false
        }
        return profile.hasPrefix("https://grovealliance.org/fhir/mobile/StructureDefinition/")
            || profile.hasPrefix("https://grovealliance.org/fhir/healthkit/StructureDefinition/")
    }

    /// Checks published Questionnaire bytes for supported extraction declarations.
    public static func isSupported(_ questionnaire: Data) -> Bool {
        !declaredProfiles(in: questionnaire).isEmpty
    }

    /// The participant producer already decoded the published Questionnaire and uses the same item rules as intake.
    public static func isSupported(_ questionnaire: Questionnaire) -> Bool {
        !declaredProfiles(in: questionnaire).isEmpty
    }

    /// Both intake and the receipt worker use the same declarations from the pinned instrument.
    public static func declaredProfiles(in questionnaire: Data) -> Set<CollectionObservationProfile> {
        guard let instrument = try? JSONDecoder().decode(ResourceProxy.self, from: questionnaire).get(if: Questionnaire.self) else {
            return []
        }
        return declaredProfiles(in: instrument)
    }

    private static func declaredProfiles(in questionnaire: Questionnaire) -> Set<CollectionObservationProfile> {
        var unsupported: [String] = []
        let profiles = declaredProfiles(in: questionnaire.item ?? [], path: "Questionnaire", unsupported: &unsupported)
        return unsupported.isEmpty ? profiles : []
    }

    /// The FHIRPath locations of items whose extraction declaration is not supported. A single one stops the extraction
    /// of every Observation from the Questionnaire.
    public static func unsupportedDeclarations(in questionnaire: Questionnaire) -> [String] {
        var unsupported: [String] = []
        _ = declaredProfiles(in: questionnaire.item ?? [], path: "Questionnaire", unsupported: &unsupported)
        return unsupported
    }

    /// Checks a derived Observation against the exact profile and code authorized by the Questionnaire.
    public static func permits(_ observation: Observation, profiles: Set<CollectionObservationProfile>) -> Bool {
        guard let canonical = observation.meta?.profile?.first?.value?.url.absoluteString,
              let profile = CollectionObservationProfile(rawValue: canonical), profiles.contains(profile),
              let measurement = profile.measurement, observation.meta?.profile == [measurement.profile] else { return false }
        return matches(observation.code.coding?.first, measurement.code)
    }

    private static func declaredProfiles(
        in items: [QuestionnaireItem], path: String, unsupported: inout [String]
    ) -> Set<CollectionObservationProfile> {
        var profiles: Set<CollectionObservationProfile> = []
        for (index, item) in items.enumerated() {
            let path = "\(path).item[\(index)]"
            do {
                switch try marking(item) {
                case .observation:
                    profiles.insert(try profile(for: item))
                case .component, .none:
                    let nested = declaredProfiles(in: item.item ?? [], path: path, unsupported: &unsupported)
                    if !nested.isEmpty {
                        // Grove follows response item children and selects only the first matching linkId.
                        guard item.type.value?.rawValue == "group", item.repeats?.value?.bool != true else { throw Unsupported.declaration }
                        profiles.formUnion(nested)
                    }
                }
            } catch {
                unsupported.append(path)
            }
        }
        return profiles
    }

    private static func marking(_ item: QuestionnaireItem) throws -> Marking {
        let markers = item.`extension`?.filter {
            $0.url.value?.url.absoluteString == observationExtractURL
        } ?? []
        guard let marker = markers.first else {
            return .none
        }
        guard markers.count == 1 else { throw Unsupported.declaration }
        switch marker.value {
        case .boolean(let flag): return flag.value?.bool == true ? .observation : .none
        case .code(let code) where code.value?.string == "independent": return .observation
        case .code(let code) where code.value?.string == "component": return .component
        default: throw Unsupported.declaration
        }
    }

    private static func profile(for item: QuestionnaireItem) throws -> CollectionObservationProfile {
        // Select Grove's first coding match before checking whether the receipt point receiver can use it.
        guard let measurement = measurements.first(where: { matches(item.code?.first, $0.code) }),
              let canonical = measurement.profile.value?.url.absoluteString,
              let profile = CollectionObservationProfile(rawValue: canonical),
              profile.measurement?.id == measurement.id, profile.permitsEffectiveTime(hasEnd: false),
              measurement.effective != .period, item.repeats?.value?.bool != true,
              // Grove emits one primary coding and plain quantitative components.
              measurement.requiredCodings.isEmpty, profile != .audiogram else {
            throw Unsupported.declaration
        }
        if !measurement.components.isEmpty {
            guard measurement.valueShape == .components, item.type.value?.rawValue == "group" else { throw Unsupported.declaration }
            var remaining = measurement.components
            for child in item.item ?? [] where try marking(child) == .component {
                guard child.repeats?.value?.bool != true,
                      let index = remaining.firstIndex(where: { matches(child.code?.first, $0.code) }),
                      supportsQuantity(child, unit: remaining[index].quantity) else {
                    throw Unsupported.declaration
                }
                remaining.remove(at: index)
            }
            guard remaining.isEmpty else { throw Unsupported.declaration }
        } else {
            let supported = switch measurement.valueShape {
            case .quantity: supportsQuantity(item, unit: measurement.quantity)
            case .coded: ["choice", "open-choice"].contains(item.type.value?.rawValue ?? "")
            default: false
            }
            guard supported else { throw Unsupported.declaration }
        }
        return profile
    }

    private static func matches(_ coding: Coding?, _ code: FHIRMeasurementDefinition.Code) -> Bool {
        coding?.system?.value?.url.absoluteString == code.system && coding?.code?.value?.string == code.value
    }

    private static func supportsQuantity(_ item: QuestionnaireItem, unit: FHIRMeasurementDefinition.Quantity?) -> Bool {
        guard let unit else {
            return false
        }
        switch item.type.value?.rawValue {
        case "quantity": return true
        case "integer", "decimal":
            let fixedUnit = item.`extension`?.first { marker in
                guard marker.url.value?.url.absoluteString == "http://hl7.org/fhir/StructureDefinition/questionnaire-unit",
                      case .coding = marker.value else { return false }
                return true
            }
            guard case .coding(let coding) = fixedUnit?.value else {
                return false
            }
            return coding.system?.value?.url.absoluteString == unit.system && coding.code?.value?.string == unit.code
        default: return false
        }
    }
}
