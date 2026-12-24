//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import Testing
import TroveAPIServer
@testable import TroveServer
import VaporTesting


/// Consent names one source type. An output that states another, or none, is refused before anything is stored.
/// Grove refuses a HealthKit graph without its source type; Trove refuses a mobile graph without one.
struct SourceTypeAdmissionTests {
    enum Evidence: CaseIterable {
        case accepted
        case missing
        case withoutAdapter
        case different
    }

    struct Output: Sendable {
        static let all: [Self] = [
            .init(resource: "ImmutablePointEvent", profile: .heartRate, otherSource: "HKQuantityTypeIdentifierRestingHeartRate"),
            .init(resource: "HealthKitBodyWeightEvent", profile: .bodyWeight, otherSource: "HKQuantityTypeIdentifierLeanBodyMass"),
            .init(resource: "HealthKitSleepEvent", profile: .sleepStage, otherSource: "HKCategoryTypeIdentifierMindfulSession"),
            .init(resource: "HealthKitWorkoutEvent", profile: .workout, otherSource: "HKWorkoutRouteTypeIdentifier")
        ]

        let resource: String
        let profile: CollectionObservationProfile
        let otherSource: String
    }

    private static let marker = "https://grovealliance.org/fhir/healthkit/StructureDefinition/healthkit-source-type"
    private static let healthKitObservation = "https://grovealliance.org/fhir/healthkit/StructureDefinition/healthkit-observation"
    private static let healthKitProvenance = "https://grovealliance.org/fhir/healthkit/StructureDefinition/healthkit-conversion-provenance"
    private static let mobileProvenance = "https://grovealliance.org/fhir/mobile/StructureDefinition/grove-mobile-conversion-provenance"

    /// Replaces the HealthKit source type of every Observation. Without a source, the graph keeps the HealthKit adapter
    /// Provenance and claims, which Grove refuses before admission.
    private static func replacingSource(in bytes: Data, with source: String?) throws -> Data {
        try changingEntries(in: bytes) { resource in
            guard resource["resourceType"] as? String == "Observation" else {
                return
            }
            var extensions = try #require(resource["extension"] as? [[String: Any]])
            let position = try #require(extensions.firstIndex { $0["url"] as? String == marker })
            if let source {
                extensions[position]["valueCode"] = source
            } else {
                extensions.remove(at: position)
            }
            if extensions.isEmpty {
                resource.removeValue(forKey: "extension")
            } else {
                resource["extension"] = extensions
            }
        }
    }

    /// The same record as a mobile graph without an adapter: no source type, no HealthKit profile on its outputs and the
    /// source-neutral conversion Provenance. Grove accepts it, so only Trove's source rule can refuse it.
    private static func withoutAdapter(_ bytes: Data) throws -> Data {
        try changingEntries(in: try replacingSource(in: bytes, with: nil)) { resource in
            let type = resource["resourceType"] as? String
            guard type == "Observation" || type == "Provenance" else {
                return
            }
            var meta = try #require(resource["meta"] as? [String: Any])
            let profiles = try #require(meta["profile"] as? [String])
            meta["profile"] = type == "Observation"
                ? profiles.filter { $0 != healthKitObservation }
                : profiles.map { $0 == healthKitProvenance ? mobileProvenance : $0 }
            resource["meta"] = meta
        }
    }

    private static func changingEntries(in bytes: Data, _ change: (inout [String: Any]) throws -> Void) throws -> Data {
        var document = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        var entries = try #require(document["entry"] as? [[String: Any]])
        for index in entries.indices {
            var resource = try #require(entries[index]["resource"] as? [String: Any])
            try change(&resource)
            entries[index]["resource"] = resource
        }
        document["entry"] = entries
        return try JSONSerialization.data(withJSONObject: document, options: [.sortedKeys, .withoutEscapingSlashes])
    }

    @Test(arguments: Output.all, Evidence.allCases)
    func outputsAreAdmittedOnlyFromTheAcceptedSourceType(output: Output, evidence: Evidence) async throws {
        try await TestApp.withApp(
            token: .participant(subject: "test-participant"), validator: ClinicalEventBatchTests.validator()
        ) { app, token in
            let fixture = try await ClinicalEventStoreTests.prepare(
                on: app,
                profile: output.profile.rawValue,
                measurementWindow: .init(calendar: .gregorian, timeZone: "UTC", start: .oldestSample(.init(_type: .oldestSample)))
            )
            let url = try #require(Bundle.module.url(forResource: output.resource, withExtension: "json"))
            let original = try LocalPointEventFixture.bytes(source: fixture.source, fixtureURL: url)
            var bytes = original
            switch evidence {
            case .accepted: break
            case .missing: bytes = try Self.replacingSource(in: bytes, with: nil)
            case .withoutAdapter: bytes = try Self.withoutAdapter(bytes)
            case .different: bytes = try Self.replacingSource(in: bytes, with: output.otherSource)
            }
            // The targets name the same outputs; a graph that Grove refuses yields none of its own.
            var submission = try ClinicalEventBatchTests.submission(original, fixture: fixture)
            submission.eventBase64 = bytes.base64EncodedString()
            try await app.test(.POST, "\(apiBasePath)/participant/sources/\(fixture.source.id)/events", beforeRequest: {
                $0.bearerAuth(token)
                $0.sourceInstallation(fixture.installationID)
                try $0.encodeJSONBody(submission)
            }) { response in
                let expected: HTTPStatus = switch evidence {
                case .accepted: .ok
                case .missing: .unprocessableEntity
                case .withoutAdapter, .different: .forbidden
                }
                #expect(response.status == expected)
            }
            if evidence != .accepted {
                try await ClinicalEventStoreTests.expectRows(events: 0, nodes: 0, facts: 0, grants: 0, on: app.db)
            }
        }
    }
}
