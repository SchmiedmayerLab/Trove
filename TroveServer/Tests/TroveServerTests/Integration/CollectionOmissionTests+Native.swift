//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Fluent
import Foundation
import GroveHealthKit
import SQLKit
import Testing
import TroveAPIServer
@testable import TroveServer
import Vapor


extension CollectionOmissionTests {
    @Test
    func nativeOmissionRejectsWrongNamespaceIdentifierAndDiagnostics() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            let valid = Self.omission(source: fixture.source, consents: [fixture.consentIDs[0]])
            var wrongNamespace = valid
            wrongNamespace.record.sourceRecord.system = "https://another.example/NamingSystem/healthkit-native-record"
            var wrongIdentifier = valid
            wrongIdentifier.record.sourceRecord.value = "an-unverified-native-identifier"
            var unknownCode = valid
            unknownCode.record.reasons = [.init(code: "mobile-input.unknown", location: "HKSample.value")]
            var freeTextLocation = valid
            freeTextLocation.record.reasons = [.init(code: "mobile-input.value-outside-domain", location: "HKSample.metadata[private]")]
            var wrongKind = valid
            wrongKind.record.kind = .fieldsOmitted
            let results = try await Self.submit(
                [wrongNamespace, wrongIdentifier, unknownCode, freeTextLocation, wrongKind], fixture: fixture, on: app
            )
            #expect(results.map(\.status) == [403, 403, 400, 400, 400])
            #expect(try await Self.count("collection_omissions", on: app) == 0)
            #expect(try await Self.count("collection_omission_reasons", on: app) == 0)
            #expect(try await Self.auditCount("collection.omission.accepted", on: app) == 0)
        }
    }

    @Test
    func diagnosticsRequireTheDeclaredHealthKitStreamAndOneRefusalReason() async throws {
        try await TestApp.withApp { app, _ in
            let weight = CollectionObservationProfile.bodyWeight
            let ecg = CollectionObservationProfile.electrocardiogram
            let weightToken = try #require(weight.nativeSourceTypeIdentifier)
            let ecgToken = try #require(ecg.nativeSourceTypeIdentifier)
            let now = Date()
            let window = CollectionMeasurementWindow(
                calendar: .gregorian,
                timeZone: "UTC",
                start: .absolute(.init(_type: .absolute, date: now.addingTimeInterval(-120))),
                end: now.addingTimeInterval(-30)
            )
            let requirements = [(weight, weightToken), (ecg, ecgToken)].map { profile, token in
                CollectionRequirement(profile: profile.rawValue, sourceKind: .participantApp, measurementWindow: window, sourceTypeIdentifier: token)
            }
            let fixture = try await ClinicalEventStoreTests.prepare(on: app, requirements: [requirements, requirements])
            let targets = [fixture.consentIDs[0]]
            let start = now.addingTimeInterval(-60)
            let validWeight = Self.omission(
                source: fixture.source, consents: targets, start: start, profile: weight.rawValue, sourceType: weightToken
            )
            let ecgReason = Components.Schemas.CollectionOmissionReason(code: "healthkit-input.ecg-evidence", location: "HKElectrocardiogram")
            var validECG = Self.omission(
                source: fixture.source, consents: targets, start: start, profile: ecg.rawValue, sourceType: ecgToken, reasons: [ecgReason]
            )
            validECG.record.effectiveEnd = start.addingTimeInterval(5)
            validECG = Self.identified(validECG, source: fixture.source)
            var wrongECGLocation = validECG
            wrongECGLocation.record.reasons[0].location = "HKSample.value"
            let rejected = Self.weightDiagnosticMismatches(for: validWeight) + [wrongECGLocation]
            let results = try await Self.submit(rejected + [validWeight, validECG], fixture: fixture, on: app)
            #expect(results.map(\.status) == [Int?](repeating: 400, count: rejected.count) + [nil, nil])
            #expect(try await Self.count("collection_omissions", on: app) == 2)
            #expect(try await Self.count("collection_omission_targets", on: app) == 2)
            #expect(try await Self.auditCount("collection.omission.accepted", on: app) == 2)
        }
    }

    @Test
    func bloodPressureRefusalAcceptsOnlyCatalogComponentPaths() async throws {
        try await TestApp.withApp { app, _ in
            let profile = CollectionObservationProfile.bloodPressure
            let token = try #require(profile.nativeSourceTypeIdentifier)
            let requirement = CollectionRequirement(profile: profile.rawValue, sourceKind: .participantApp, sourceTypeIdentifier: token)
            let fixture = try await ClinicalEventStoreTests.prepare(on: app, requirements: [[requirement], [requirement]])
            let components = try #require(profile.measurement).components
            let reports = (components.map(\.id) + ["unknown"]).map { component in
                Self.omission(
                    source: fixture.source,
                    consents: [fixture.consentIDs[0]],
                    profile: profile.rawValue,
                    sourceType: token,
                    reasons: [.init(code: "mobile-input.required-component-missing", location: "HKCorrelation.objects[\(component)]")]
                )
            }
            let results = try await Self.submit(reports, fixture: fixture, on: app)
            #expect(!components.isEmpty)
            #expect(results.dropLast().allSatisfy { $0.receipt != nil })
            #expect(results.last?.status == 400)
            #expect(try await Self.count("collection_omission_targets", on: app) == components.count)
        }
    }

    @Test
    func workoutRouteOmissionRequiresTheRouteConsentForNewTargets() async throws {
        try await TestApp.withApp { app, _ in
            let profile = CollectionObservationProfile.workout.rawValue
            let now = Date()
            let fixture = try await ClinicalEventStoreTests.prepare(
                on: app,
                profile: profile,
                measurementWindow: .init(
                    calendar: .gregorian,
                    timeZone: "UTC",
                    start: .absolute(.init(_type: .absolute, date: now.addingTimeInterval(-120))),
                    end: now.addingTimeInterval(-30)
                ),
                routeStudies: [0]
            )
            let start = now.addingTimeInterval(-60)
            var omission = Self.omission(
                source: fixture.source,
                consents: [fixture.consentIDs[0]],
                start: start,
                profile: profile,
                sourceType: SampleType.workoutRoute.hkSampleType.identifier,
                reasons: [.init(code: "mobile-input.empty-recording-series", location: "HKSample")]
            )
            omission.record.effectiveEnd = start.addingTimeInterval(5)
            omission = Self.identified(omission, source: fixture.source)
            let accepted = try await Self.submit([omission], fixture: fixture, on: app)
            let receipt = try #require(accepted.first?.receipt)
            let retry = try await Self.submit([omission], fixture: fixture, on: app)
            #expect(retry.first?.receipt == receipt)
            omission.consentIds = fixture.consentIDs.map { $0.uuidString.lowercased() }
            let expanded = try await Self.submit([omission], fixture: fixture, on: app)
            #expect(expanded.first?.status == 403)
            #expect(try await Self.count("collection_omission_targets", on: app) == 1)
        }
    }

    @Test(.enabled(if: Environment.get("TROVE_TEST_POSTGRES_PORT") == nil, "Uses a SQLite trigger for the timing fixture"))
    func revocationAfterPreflightIsReportedOnTheRemainingOmissionMember() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            let database = try #require(app.db as? any SQLDatabase)
            // Revoke while committing the first member, after both its installation checks.
            try await database.raw("""
                CREATE TRIGGER revoke_after_omission_insert AFTER INSERT ON collection_omissions
                BEGIN
                    UPDATE source_installations SET revoked_at = created_at WHERE source_id = NEW.source_id;
                END
                """)
                .run()
            let first = Self.omission(source: fixture.source, consents: fixture.consentIDs)
            let second = Self.omission(source: fixture.source, consents: fixture.consentIDs)
            let results = try await Self.submit([first, second], fixture: fixture, on: app)
            #expect(results.first?.receipt?.omissionId == first.omissionId)
            guard case .refused(let problem) = try #require(results.last) else {
                Issue.record("Expected an inactive installation refusal")
                return
            }
            #expect(problem.reportsInactiveInstallation)
            #expect(try await Self.count("collection_omissions", on: app) == 1)
        }
    }
}


extension CollectionOmissionTests {
    private static func weightDiagnosticMismatches(
        for validWeight: Components.Schemas.CollectionOmission
    ) -> [Components.Schemas.CollectionOmission] {
        let rejectedReasons: [(Components.Schemas.CollectionOmissionKind, [Components.Schemas.CollectionOmissionReason])] = [
            (.recordRefused, [.init(code: "healthkit-input.ecg-evidence", location: "HKElectrocardiogram")]),
            (.recordRefused, validWeight.record.reasons + [.init(code: "mobile-input.value-shape-invalid", location: "HKSample.value")]),
            (.recordRefused, [.init(code: "mobile-input.empty-recording-series", location: "HKSample")]),
            (.recordRefused, [.init(code: "mobile-input.required-metadata-missing", location: "HKWorkout.workoutActivities.endDate")]),
            (.fieldsOmitted, [.init(code: "mobile-omission.recording-method", location: "Observation.extension")]),
            (.fieldsOmitted, [.init(code: "mobile-omission.source-offset", location: "Observation.effectivePeriod.start")])
        ]
        return rejectedReasons.map { kind, reasons in
            var report = validWeight
            report.omissionId = UUID().uuidString.lowercased()
            report.record.kind = kind
            report.record.reasons = reasons
            return report
        }
    }
}
