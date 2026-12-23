// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import GroveSensorKitFHIR
import SQLKit
import Testing
import TroveAPIServer
import TroveAPITypes
@testable import TroveServer
import Vapor
import VaporTesting


struct StudyParticipantCollectionStatusTests {
    private typealias Window = Components.Schemas.StudyParticipantCollectionStatus

    private static func collection(_ study: UUID, on app: Application, at instant: Date? = nil) async throws -> [Window] {
        try await TeamFixtures.grant(["/Test Group/researcher", "/Test Group/data-reader"], on: app.db)
        return try await TaskClock.$now.withValue({ instant ?? Date() }) {
            try await AuthContext.$current.withValue(StudyParticipantStatusTests.reader) {
                let page = try await app.grove[StudyService.self].participantStatusPage(studyID: study, after: nil, limit: 1)
                return try #require(page.items.first?.collection)
            }
        }
    }

    private static func expectAbsent(_ identifiers: [UUID], study: UUID, on app: Application) async throws {
        let response = try await app.sendRequest(.GET, "\(apiBasePath)/studies/\(study)/participants") {
            $0.bearerAuth(try await TaskCompletionFixture.reader())
        }
        #expect(response.status == .ok)
        for identifier in identifiers {
            #expect(!response.body.string.lowercased().contains(identifier.uuidString.lowercased()))
        }
    }

    private static func window(start: Date, end: Date? = nil) -> CollectionMeasurementWindow {
        .init(calendar: .gregorian, timeZone: "UTC", start: .absolute(.init(_type: .absolute, date: start)), end: end)
    }

    /// Heart rate is open-ended, body weight has not started, and body mass ends within the hour.
    private static func appRequirements(now: Date) -> [CollectionRequirement] {
        [
            .init(profile: CollectionObservationProfile.heartRate.rawValue, sourceKind: .participantApp),
            .init(
                profile: CollectionObservationProfile.bodyWeight.rawValue,
                sourceKind: .participantApp,
                measurementWindow: window(start: now.addingTimeInterval(30 * 86_400)),
                requirement: .optional
            ),
            .init(
                profile: CollectionObservationProfile.bodyWeight.rawValue,
                sourceKind: .participantApp,
                measurementWindow: window(start: now.addingTimeInterval(-7200), end: now.addingTimeInterval(3600)),
                sourceTypeIdentifier: "HKQuantityTypeIdentifierBodyMass"
            )
        ]
    }

    @Test
    func participantAppWindowsDistinguishEveryStateWithoutInferringMissingData() async throws {
        try await TestApp.withApp { app, _ in
            let now = Date()
            let fixture = try await ClinicalEventStoreTests.prepare(on: app, consentCount: 1, requirements: [Self.appRequirements(now: now), []])
            let study = fixture.studyIDs[0]
            let initial = try await Self.collection(study, on: app)
            #expect(initial.map(\.state) == [.noDataYet, .notExpected, .noDataYet])
            #expect(initial.map(\.requirement) == [.required, .optional, .required])
            #expect(initial.allSatisfy { $0.failure == nil && $0.lastDeliveryAt == nil && $0.acceptedThrough == nil })

            let event = try ClinicalEventStoreTests.event(source: fixture.source)
            try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                _ = try await ClinicalEventStore(database: app.db).accept(
                    event, sourceID: fixture.source.id, targets: fixture.targets(for: event, studies: [0]), installation: fixture.installation
                )
            }
            // Two hours later the body mass window has ended without data and the app has not synchronized since.
            let later = try await Self.collection(study, on: app, at: now.addingTimeInterval(7200))
            #expect(later.map(\.state) == [.delivered, .notExpected, .delayed])
            #expect(later[0].lastDeliveryAt != nil && later[2].lastDeliveryAt == nil && later[2].failure == nil)

            let refused = CollectionOmissionTests.omission(
                source: fixture.source,
                consents: [fixture.consentIDs[0]],
                start: now.addingTimeInterval(-1800),
                profile: CollectionObservationProfile.bodyWeight.rawValue,
                sourceType: "HKQuantityTypeIdentifierBodyMass"
            )
            let receipts = try await CollectionOmissionTests.submit([refused], fixture: fixture, on: app)
            try #require(receipts.first?.receipt != nil)
            let omitted = try await Self.collection(study, on: app, at: now.addingTimeInterval(7200))
            #expect(omitted[2].state == .knownFailure && omitted[2].failure == .recordsRefused && omitted[2].refusedRecords == 1)
            #expect(omitted[0].refusedRecords == 0 && omitted[0].state == .delivered)

            try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                _ = try await app.grove[SourceBindingService.self].revoke(id: fixture.source.id)
            }
            let revoked = try await Self.collection(study, on: app)
            #expect(revoked[0].state == .knownFailure && revoked[0].failure == .sourceRevoked && revoked[0].lastDeliveryAt != nil)
            #expect(revoked[1].state == .notExpected && revoked[1].failure == nil)
        }
    }

    /// The participant has a HealthKit source only, so a SensorKit window has no known source.
    @Test
    func appWindowWithoutASourceOfItsRepositoryIsUnknown() async throws {
        try await TestApp.withApp { app, _ in
            let definition = try #require(SensorKitCatalog.current.entries.first { $0.structuredContract == .deviceUsage }?.implementedOutput)
            let requirement = try CollectionRequirement(
                profile: #require(definition.observation?.primaryProfile),
                sourceKind: .participantApp,
                measurementWindow: Self.window(start: Date().addingTimeInterval(-3600), end: Date().addingTimeInterval(60)),
                sourceTypeIdentifier: definition.sourceToken
            )
            let fixture = try await ClinicalEventStoreTests.prepare(on: app, consentCount: 1, requirements: [[requirement], []])
            #expect(fixture.source.repositoryKind == .healthKit)
            let status = try await Self.collection(fixture.studyIDs[0], on: app, at: Date().addingTimeInterval(7200))
            #expect(status.map(\.state) == [.unknown] && status.first?.failure == nil)
        }
    }

    @Test
    func providerWindowReportsScanProgressAndRecordedProviderFailures() async throws {
        // The fixture writes dates directly, so give both studies an exact boundary at database precision.
        let anchor = Date(timeIntervalSinceReferenceDate: Date().timeIntervalSinceReferenceDate.rounded(.down))
        let start = anchor.addingTimeInterval(-3600)
        try await TestApp.withApp { app, _ in
            let authorization = ProviderFixture.Authorization()
            let registration = try ProviderFixture.registration(sourceTokens: ["getmeas:1"])
            let fixture = try await ProviderIngestionFixture.prepare(
                on: app, authorization: authorization, registration: registration, measurementStarts: [start, start]
            )
            let study = fixture.studyIDs[0]
            let connected = try #require(try await Self.collection(study, on: app).first)
            #expect(connected.state == .noDataYet && connected.sourceKind == .serverWorker && connected.acceptedThrough == nil)

            let upstream = ProviderIngestionFixture.Upstream(measuredAt: anchor.addingTimeInterval(-30))
            let worker = try ProviderIngestionFixture.worker(
                on: app, prepared: fixture, authorization: authorization, upstream: upstream, validator: ClinicalEventBatchTests.validator()
            )
            try #require(try await worker.run(connectionID: fixture.connection.id, sourceToken: "getmeas:1"))
            let delivered = try #require(try await Self.collection(study, on: app).first)
            #expect(delivered.state == .delivered && delivered.sourceTypeIdentifier == "getmeas:1")
            #expect(delivered.acceptedThrough != nil && delivered.lastDeliveryAt != nil)

            let sql = try ProviderSQL.sql(app.db)
            // The worker records a transient failure of this stream.
            try await sql.raw("""
                INSERT INTO provider_worker_states (connection_id, last_source_token, outcome, failure_count, failure_kind)
                VALUES (\(bind: fixture.connection.id), 'getmeas:1', 'failed', 1, 'transient')
                ON CONFLICT (connection_id) DO UPDATE SET last_source_token = 'getmeas:1', outcome = 'failed', failure_count = 1,
                    failure_kind = 'transient'
                """)
                .run()
            let failing = try #require(try await Self.collection(study, on: app, at: Date().addingTimeInterval(3600)).first)
            #expect(failing.state == .knownFailure)
            #expect(failing.failure == .providerError)
            #expect(failing.lastDeliveryAt != nil)

            let service = try ProviderFixture.service(on: app, authorization: authorization)
            _ = try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                try await service.disconnect(id: fixture.connection.id)
            }
            let disconnected = try #require(try await Self.collection(study, on: app, at: Date().addingTimeInterval(3600)).first)
            #expect(disconnected.state == .knownFailure && disconnected.failure == .providerDisconnected)
            try await Self.expectAbsent([fixture.connection.id, fixture.connection.sourceID, registration.id], study: study, on: app)
        }
    }

    @Test(arguments: [800_000_000.000_000_4, 800_000_000.000_111_938])
    func unscannedProviderWindowHasNoProgressWithFractionalBounds(startSeconds: Double) async throws {
        try await TestApp.withApp { app, _ in
            let authorization = ProviderFixture.Authorization()
            let fixture = try await ProviderIngestionFixture.prepare(on: app, authorization: authorization)
            // A database timestamp round trip can move either of these starts to a neighboring microsecond.
            let start = Date(timeIntervalSinceReferenceDate: startSeconds)
            let end = Date(timeIntervalSinceReferenceDate: 800_000_120)
            let window = start..<end
            let store = try ProviderCoverageStore(connectionID: fixture.connection.id, sourceToken: "getmeas:1", sql: ProviderSQL.sql(app.db))
            let profile = CollectionObservationProfile.bodyWeight.rawValue
            #expect(try await store.coveredThrough(profile: profile, window: window, purpose: .ordinary) == nil)
        }
    }

    @Test
    func providerRequirementWithoutConnectionIsUnknown() async throws {
        try await TestApp.withApp { app, _ in
            let requirements: [CollectionRequirement] = (0..<CollectionObservationProfile.maximumRequirements).map { _ in
                .init(
                    profile: CollectionObservationProfile.bodyWeight.rawValue,
                    sourceKind: .serverWorker,
                    providerRegistrationID: UUID(),
                    sourceTypeIdentifier: "getmeas:1"
                )
            }
            let fixture = try await ClinicalEventStoreTests.prepare(on: app, consentCount: 1, requirements: [requirements, []])
            let result = try await Self.collection(fixture.studyIDs[0], on: app, at: Date().addingTimeInterval(86_400))
            #expect(result.count == CollectionObservationProfile.maximumRequirements)
            #expect(result.allSatisfy { $0.state == .unknown && $0.failure == nil && $0.lastDeliveryAt == nil })
        }
    }
}
