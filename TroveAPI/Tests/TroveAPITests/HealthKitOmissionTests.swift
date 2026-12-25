// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

#if canImport(HealthKit)

import Foundation
import GroveFHIRContract
import GroveHealthKit
import GroveHealthKitFHIR
import HealthKit
import Testing
@testable import TroveAPIClient
@testable import TroveHealthKit


struct HealthKitOmissionTests {
    private typealias Fixture = HeartRatePlannerFixture

    @Test
    func workoutRouteDraftNamesTheQueriedRouteType() throws {
        let draft = HealthKitAcquisition.OmissionDraft(
            kind: .recordRefused,
            stream: .workoutRoute,
            sampleID: UUID(),
            start: Fixture.date(110),
            end: Fixture.date(120),
            reasons: [try .init(code: "mobile-input.empty-recording-series", location: "HKSample")],
            consentIDs: [UUID()]
        )
        let omission = try draft.omission(recordSystem: "https://example.org/native")
        #expect(omission.profile == CollectionObservationProfile.workout.rawValue)
        #expect(try omission.sourceTypeIdentifier == HealthKitAcquisition.sampleType(for: .workoutRoute).identifier)
    }

    @Test
    func bloodPressureRefusalCarriesTheProducerComponentPath() throws {
        let profile = CollectionObservationProfile.bloodPressure
        let stream = try HealthKitQueryDefinition.Stream(profile)
        let date = Fixture.date(110)
        let readings = [HKQuantityTypeIdentifier.bloodPressureSystolic, .bloodPressureDiastolic].map { type in
            HKQuantitySample(
                type: HKQuantityType(type),
                quantity: HKQuantity(unit: .millimeterOfMercury(), doubleValue: type == .bloodPressureSystolic ? 120 : 80),
                start: date,
                end: date
            )
        }
        // HealthKit requires both readings at construction. Exercise the converter's typed refusal at the acquisition boundary.
        let sample = HKCorrelation(type: HKCorrelationType(.bloodPressure), start: date, end: date, objects: Set(readings))
        let components = try #require(profile.measurement).components
        #expect(!components.isEmpty)
        for component in components {
            let error = HealthKitConversionError.invalidValue(.bloodPressure, .requiredComponentMissing(component: component.id))
            let draft = try #require(try HealthKitAcquisition.refusalOmission(error, sample: sample, stream: stream, consents: [UUID()]))
            let omission = try draft.omission(recordSystem: "https://example.org/native")
            let reason = try CollectionOmission.Reason(
                code: "mobile-input.required-component-missing", location: "HKCorrelation.objects[\(component.id)]"
            )
            #expect(omission.kind == .recordRefused && omission.reasons == [reason])
            #expect(omission.sourceTypeIdentifier == sample.sampleType.identifier)
        }
    }

    @Test
    func refusedSampleIsSkippedWithAnOmissionWhileItsSiblingIsCollected() async throws {
        try await Self.withBodyFatPercentage { journal, snapshot in
            let valid = Self.sample(fraction: 0.275, zone: true)
            let refused = Self.sample(fraction: -0.05, zone: true)
            let delta = HealthKitAcquisition.Delta(added: [valid, refused], deletedIDs: [], nextAnchor: QueryAnchor(HKQueryAnchor(fromValue: 1)))
            let prepared = try await Self.prepare(delta, journal: journal, snapshot: snapshot)
            #expect(prepared.payloads.count == 1)
            let omission = try #require(prepared.omissions.first)
            #expect(prepared.omissions.count == 1)
            let stream = try Self.bodyFatStream
            #expect(omission.kind == .recordRefused && omission.sampleID == refused.uuid && omission.stream == stream)
            #expect(omission.consentIDs == Set(try #require(prepared.payloads.first).targets.map(\.consentID)))
            #expect(omission.reasons.allSatisfy { $0.code.hasPrefix("mobile-input.") && !$0.location.isEmpty })
            #expect(omission.start == refused.startDate && omission.end == nil)
        }
    }

    @Test
    func recordWithoutItsTimeZoneIsCollectedAndReportsTheOmittedOffset() async throws {
        try await Self.withBodyFatPercentage { journal, snapshot in
            let sample = Self.sample(fraction: 0.275, zone: false)
            let delta = HealthKitAcquisition.Delta(added: [sample], deletedIDs: [], nextAnchor: QueryAnchor(HKQueryAnchor(fromValue: 1)))
            let prepared = try await Self.prepare(delta, journal: journal, snapshot: snapshot)
            #expect(prepared.payloads.count == 1)
            let omission = try #require(prepared.omissions.first)
            #expect(omission.kind == .fieldsOmitted && omission.sampleID == sample.uuid)
            #expect(omission.reasons.map(\.code).contains("mobile-omission.source-offset"))
            #expect(omission.consentIDs == Set(try #require(prepared.payloads.first).targets.map(\.consentID)))
        }
    }

    @Test
    func omissionCommitsWithTheCursorAndRetainsNoClinicalValue() async throws {
        try await Self.withBodyFatPercentage { journal, snapshot in
            let refused = Self.sample(fraction: -0.05, zone: true)
            let delta = HealthKitAcquisition.Delta(added: [refused], deletedIDs: [], nextAnchor: QueryAnchor(HKQueryAnchor(fromValue: 1)))
            let prepared = try await Self.prepare(delta, journal: journal, snapshot: snapshot)
            #expect(prepared.payloads.isEmpty)
            let setup = try await journal.sourceSetup(for: DeliveryFixture.epoch)
            let system = try #require(setup.binding).source.nativeRecordIdentifierSystem().rawValue
            let omissions = try prepared.omissions.map { try $0.omission(recordSystem: system) }
            let checkpoint = try await journal.checkpoint(for: DeliveryFixture.sourceID)
            _ = try await journal.stage(
                from: checkpoint,
                nextCursor: Data([7]),
                payloads: prepared.payloads,
                recordingDeclarations: prepared.recordingDeclarations,
                omissions: omissions
            )
            #expect(try await journal.checkpoint(for: DeliveryFixture.sourceID).cursor == Data([7]))
            let id = try #require(await journal.pendingOmissionIDs().first)
            let retained = try #require(await journal.omission(id))
            #expect(retained.recordValue == refused.uuid.uuidString.lowercased() && retained.recordSystem == system)
            #expect(retained.sourceTypeIdentifier == HKQuantityTypeIdentifier.bodyFatPercentage.rawValue)
            let profile = try Self.bodyFatStream.profile.rawValue
            #expect(retained.profile == profile)
            let body = try #require(JSONSerialization.jsonObject(with: retained.canonicalBytes) as? [String: Any])
            #expect(body["valueQuantity"] == nil)
        }
    }

    @Test
    func refusalOfTheStreamItselfBlocksInsteadOfOmittingEveryRecord() throws {
        let sample = Self.sample(fraction: 0.275, zone: true)
        let consents: Set<UUID> = [UUID()]
        let systemic: [HealthKitConversionError] = [
            .notYetConvertible(.bodyMass), .unregisteredSourceType("HKQuantityTypeIdentifierSynthetic"), .dependency("Synthetic")
        ]
        for error in systemic {
            #expect(try HealthKitAcquisition.refusalOmission(error, sample: sample, stream: Self.bodyFatStream, consents: consents) == nil)
        }
        let content = HealthKitConversionError.invalidValue(.bodyFatPercentage, .outsideDomain)
        #expect(try HealthKitAcquisition.refusalOmission(content, sample: sample, stream: Self.bodyFatStream, consents: consents) != nil)
        #expect(try HealthKitAcquisition.refusalOmission(content, sample: sample, stream: Self.bodyFatStream, consents: []) == nil)
    }

    @Test
    func documentStreamsBlockAndMeasurementStreamsOmit() throws {
        for stream in HealthKitQueryDefinition.Stream.allCases {
            #expect(stream.refusalPolicy == (stream.timeBasis == .measurementTime ? .omitRecord : .block))
        }
        let document = try #require(HealthKitQueryDefinition.Stream.allCases.first { $0.timeBasis != .measurementTime })
        let clinical = HealthKitConversionError.clinicalRecord(.undecodable)
        #expect(try HealthKitAcquisition.refusalOmission(
            clinical, sample: Self.sample(fraction: 0.01, zone: true), stream: document, consents: [UUID()]
        ) == nil)
    }

    @Test
    func exporterWarningsAreTrimmedToTheBytesTheOmittedFilesLeave() throws {
        // Every location is 256 bytes: 60 files of 296 bytes leave 4,240 of 22,000 bytes, room for 11 warnings of 384 bytes.
        let location = { (index: Int) in String(format: "%03d", index) + String(repeating: "x", count: 253) }
        let code = "mobile-omission." + String(repeating: "a", count: 112)
        let warnings = (0..<32).map { ProducerDiagnostic(code: code, reason: "Synthetic", location: location($0), severity: .warning) }
        let files = try (0..<60).map { try CollectionOmission.Reason(code: "mobile-input.recording-payload-too-large", location: location($0)) }
        let draft = try #require(try HealthKitAcquisition.fieldOmission(
            warnings, sample: Self.sample(fraction: 0.275, zone: true), stream: Self.bodyFatStream, consents: [UUID()], omittedFiles: files
        ))
        let omission = try draft.omission(recordSystem: "https://example.org/native")
        let kept = omission.reasons.filter { $0.code == code }
        #expect(Set(files).isSubset(of: omission.reasons))
        #expect(kept.map(\.location) == (0..<11).map(location))
    }
}


extension HealthKitOmissionTests {
    private static var bodyFatStream: HealthKitQueryDefinition.Stream {
        get throws {
            try #require(HealthKitQueryDefinition.Stream(rawValue: HKQuantityTypeIdentifier.bodyFatPercentage.rawValue))
        }
    }

    private static func withBodyFatPercentage(
        _ operation: (EventDeliveryJournal, ParticipantCollectionSnapshot) async throws -> Void
    ) async throws {
        let stream = try Self.bodyFatStream
        let definition = try HealthKitQueryDefinition(stream: stream, kind: .live, start: Fixture.liveStart)
        try await DeliveryFixture.withJournal(query: definition.encoded()) { journal, _ in
            var plan = Fixture.plan(start: 50, end: 175)
            plan.windows[0].requirements[0].profile = stream.profile.rawValue
            plan.windows[0].requirements[0].sourceTypeIdentifier = stream.sourceTypeIdentifier
            let state = try await Fixture.retain([plan], in: journal)
            try await operation(journal, #require(state.snapshot))
        }
    }

    private static func prepare(
        _ delta: HealthKitAcquisition.Delta, journal: EventDeliveryJournal, snapshot: ParticipantCollectionSnapshot
    ) async throws -> HealthKitAcquisition.PreparedPage {
        let app = try ApplicationDevice(name: "Trove Test", bundleIdentifier: "org.trove.test", version: "1", build: "1")
        let host = try HostDevice(operatingSystemVersion: "27.2")
        let setup = try await journal.sourceSetup(for: DeliveryFixture.epoch)
        let exporter = try await HealthKitAcquisition.exporter(
            source: #require(setup.binding).source,
            privacy: journal.identityScope(for: DeliveryFixture.sourceID),
            application: app,
            host: host,
            stream: Self.bodyFatStream
        )
        return try await HealthKitAcquisition.prepare(
            delta,
            exporter: exporter,
            snapshot: snapshot,
            timing: .init(
                batchInstant: Fixture.date(200),
                records: Dictionary(uniqueKeysWithValues: delta.added.map { ($0.uuid, Fixture.date(200)) }),
                deletions: [:]
            ),
            stream: Self.bodyFatStream
        )
    }

    private static func sample(fraction: Double, zone: Bool) -> HKQuantitySample {
        HKQuantitySample(
            type: HKQuantityType(.bodyFatPercentage),
            quantity: HKQuantity(unit: .percent(), doubleValue: fraction),
            start: Fixture.date(110),
            end: Fixture.date(110),
            metadata: zone ? [HKMetadataKeyTimeZone: "UTC"] : nil
        )
    }
}
#endif
