//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import Testing
import TroveAPITypes
@testable import TroveServer


/// Only the current collection policy schema is read.
struct PublicationSchemaVersionTests {
    private static let studyID = UUID(uuidString: "6C2B1F0E-6E8B-4C33-9D0B-0D4C49A50A11")!  // swiftlint:disable:this force_unwrapping

    @Test
    func previousPolicySchemaIsRefused() throws {
        let heartRate = CollectionRequirement(
            profile: CollectionObservationProfile.heartRate.rawValue,
            sourceKind: .participantApp,
            sourceTypeIdentifier: "HKQuantityTypeIdentifierHeartRate"
        )
        let policy = try PublishedCollectionPolicy.compile(
            studyID: Self.studyID, revision: 1, requirements: [heartRate], receivesDeviceUnitIdentifiers: false
        )
        var json = try #require(JSONSerialization.jsonObject(with: policy.archiveBytes()) as? [String: Any])
        json["schemaVersion"] = 6
        let previous = try JSONDecoder().decode(PublishedCollectionPolicy.self, from: JSONSerialization.data(withJSONObject: json))
        #expect(throws: ServerError.self) { try previous.validatedRequirements(studyID: Self.studyID, revision: 1) }
        // Version 6 archives have no unavailable requirements.
        json["unavailableRequirements"] = nil
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(PublishedCollectionPolicy.self, from: JSONSerialization.data(withJSONObject: json))
        }
    }

    @Test
    func currentPoliciesRecordUnavailableOptionalRequirementsAndGrantNone() throws {
        let available = CollectionRequirement(
            profile: CollectionObservationProfile.heartRate.rawValue,
            sourceKind: .participantApp,
            sourceTypeIdentifier: "HKQuantityTypeIdentifierHeartRate"
        )
        let unavailable = CollectionRequirement(
            profile: CollectionObservationProfile.heartRate.rawValue,
            sourceKind: .participantApp,
            sourceTypeIdentifier: "HKQuantityTypeIdentifierUnimplementedSource",
            requirement: .optional
        )
        let policy = try PublishedCollectionPolicy.compile(
            studyID: Self.studyID,
            revision: 2,
            requirements: [available],
            receivesDeviceUnitIdentifiers: false,
            unavailableRequirements: [unavailable]
        )
        let decoded = try JSONDecoder().decode(PublishedCollectionPolicy.self, from: policy.archiveBytes())
        #expect(decoded == policy && decoded.schemaVersion == PublishedCollectionPolicy.currentSchemaVersion)
        #expect(try decoded.validatedRequirements(studyID: Self.studyID, revision: 2) == [available])
        #expect(decoded.unavailableRequirements == [unavailable])

        let required = CollectionRequirement(
            profile: unavailable.profile,
            sourceKind: unavailable.sourceKind,
            sourceTypeIdentifier: unavailable.sourceTypeIdentifier,
            requirement: .required
        )
        #expect(throws: ServerError.self) {
            try PublishedCollectionPolicy.compile(
                studyID: Self.studyID,
                revision: 2,
                requirements: [available],
                receivesDeviceUnitIdentifiers: false,
                unavailableRequirements: [required]
            )
        }
        // An unsupported native source cannot be granted.
        #expect(throws: ServerError.self) {
            try PublishedCollectionPolicy.compile(
                studyID: Self.studyID, revision: 2, requirements: [unavailable], receivesDeviceUnitIdentifiers: false
            )
        }
    }

    @Test
    func draftRequirementsMayNameUnimplementedNativeSources() throws {
        let unsupported = CollectionRequirement(
            profile: CollectionObservationProfile.heartRate.rawValue,
            sourceKind: .participantApp,
            sourceTypeIdentifier: "HKQuantityTypeIdentifierUnimplementedSource"
        )
        #expect(!unsupported.hasSupportedNativeSource)
        try CollectionRequirement.validate([unsupported], requiringSupportedSources: false)
        #expect(throws: ServerError.self) { try CollectionRequirement.validate([unsupported]) }
        let unknownProfile = CollectionRequirement(
            profile: "https://example.org/unknown",
            sourceKind: .participantApp,
            sourceTypeIdentifier: "HKQuantityTypeIdentifierHeartRate"
        )
        #expect(throws: ServerError.self) { try CollectionRequirement.validate([unknownProfile], requiringSupportedSources: false) }
    }
}
