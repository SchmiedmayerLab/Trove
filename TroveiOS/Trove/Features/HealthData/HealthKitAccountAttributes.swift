//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//


import Foundation
import GroveHealthKit
import HealthKit
import TroveAPITypes


@MainActor
enum HealthKitAccountAttributes {
    typealias Attribute = Components.Schemas.AccountAttribute
    typealias Observation = Components.Schemas.AccountAttributeObservation

    static func requestAccess(using healthKit: GroveHealthKit.HealthKit) async throws {
        guard HKHealthStore.isHealthDataAvailable() else { throw TroveAccountError.clientUnavailable }
        let types: Set<HKObjectType> = [
            HealthKitCharacteristic<HKBiologicalSex>.biologicalSex.hkType,
            HealthKitCharacteristic<HKBloodType>.bloodType.hkType,
            HealthKitCharacteristic<DateComponents>.dateOfBirthComponents.hkType,
            HealthKitCharacteristic<HKFitzpatrickSkinType>.fitzpatrickSkinType.hkType,
            HealthKitCharacteristic<HKWheelchairUse>.wheelchairUse.hkType
        ]
        try await healthKit.askForAuthorization(for: .init(read: types))
    }

    static func read(from store: HKHealthStore) -> [Observation] {
        var observations: [Observation] = []
        func append(_ attribute: Attribute, _ value: String) {
            observations.append(.init(observationId: UUID().uuidString.lowercased(), attribute: attribute, observedAt: Date(), value: value))
        }
        func enumeration(_ attribute: Attribute, _ code: Int?) {
            if let code, code > 0 { append(attribute, String(code)) }
        }
        enumeration(.biologicalSex, try? HealthKitCharacteristic<HKBiologicalSex>.biologicalSex.value(in: store).rawValue)
        enumeration(.bloodType, try? HealthKitCharacteristic<HKBloodType>.bloodType.value(in: store).rawValue)
        enumeration(
            .fitzpatrickSkinType, try? HealthKitCharacteristic<HKFitzpatrickSkinType>.fitzpatrickSkinType.value(in: store).rawValue
        )
        enumeration(.wheelchairUse, try? HealthKitCharacteristic<HKWheelchairUse>.wheelchairUse.value(in: store).rawValue)
        if let date = try? HealthKitCharacteristic<DateComponents>.dateOfBirthComponents.value(in: store),
           let year = date.year, let month = date.month, let day = date.day,
           (1...9_999).contains(year), date.isValidDate(in: Calendar(identifier: .gregorian)) {
            append(.dateOfBirth, String(format: "%04d-%02d-%02d", locale: Locale(identifier: "en_US_POSIX"), year, month, day))
        }
        return observations
    }
}
