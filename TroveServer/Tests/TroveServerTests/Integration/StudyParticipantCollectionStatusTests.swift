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
        try await TaskClock.$source.withValue({ instant ?? Date() }) {
            try await AuthContext.$current.withValue(StudyParticipantStatusTests.reader) {
                let page = try await app.grove[StudyService.self].participantStatusPage(studyID: study, after: nil, limit: 1)
                return try #require(page.items.first?.collection)
            }
        }
    }

    private static func collectBodyWeight(
        _ fixture: ProviderIngestionFixture.Prepared, authorization: ProviderFixture.Authorization, measuredAt: Date, on app: Application
    ) async throws {
        let study = fixture.studyIDs[0]
        let upstream = ProviderIngestionFixture.Upstream(measuredAt: measuredAt)
        let worker = try ProviderIngestionFixture.worker(
            on: app, prepared: fixture, authorization: authorization, upstream: upstream, validator: ClinicalEventBatchTests.validator()
        )
        try #require(try await worker.run(connectionID: fixture.connection.id))
        // Current data and the history before it are separate facts.
        let started = try #require(try await Self.collection(study, on: app).first)
        #expect(started.state == .delivered && started.acceptedThrough != nil && started.history == .loading)
        try #require(try await worker.run(
            connectionID: fixture.connection.id, now: Date().addingTimeInterval(120)
        ))
        let delivered = try #require(try await Self.collection(study, on: app).first)
        #expect(delivered.state == .delivered && delivered.sourceTypeIdentifier == "getmeas:1")
        #expect(delivered.acceptedThrough != nil && delivered.lastDeliveryAt != nil && delivered.history == .complete)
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

    /// Heart rate is open-ended, sleep stages have not started, and body mass ends within the hour.
    private static func appRequirements(now: Date) -> [CollectionRequirement] {
        [
            .nativeHeartRate(),
            .init(
                profile: CollectionObservationProfile.sleepStage.rawValue,
                sourceKind: .participantApp,
                measurementWindow: window(start: now.addingTimeInterval(30 * 86_400)),
                sourceTypeIdentifier: "HKCategoryTypeIdentifierSleepAnalysis",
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
            #expect(connected.state == .noDataYet && connected.sourceKind == .serverWorker)
            #expect(connected.acceptedThrough == nil && connected.history == .loading)

            try await Self.collectBodyWeight(fixture, authorization: authorization, measuredAt: anchor.addingTimeInterval(-30), on: app)

            let sql = try ProviderSQL.sql(app.db)
            // The feed keeps its last failure until an attempt succeeds.
            try await sql.raw("UPDATE provider_checkpoints SET failure_count = 1, failure_kind = 'transient' WHERE purpose = 'changes'").run()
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

    /// The Linux clock reads nanoseconds. Rounded to the database's microseconds, this time is later than the time itself.
    @Test
    func providerWindowAcceptsATimeFinerThanTheDatabaseKeeps() async throws {
        let anchor = Date(timeIntervalSinceReferenceDate: Date().timeIntervalSinceReferenceDate.rounded(.down))
        let start = anchor.addingTimeInterval(-3600)
        try await TestApp.withApp { app, _ in
            let registration = try ProviderFixture.registration(sourceTokens: ["getmeas:1"])
            let fixture = try await ProviderIngestionFixture.prepare(
                on: app, authorization: .init(), registration: registration, measurementStarts: [start, start]
            )
            let status = try await Self.collection(fixture.studyIDs[0], on: app, at: anchor.addingTimeInterval(60.000_000_6))
            #expect(status.map(\.state) == [.noDataYet] && status.first?.acceptedThrough == nil)
        }
    }

    @Test
    func failingHistoryIsAFailureAndDoesNotHideCurrentProgress() async throws {
        try await TestApp.withApp { app, _ in
            let scenario = try await WithingsAccountFixture.prepare(on: app)
            try await scenario.run(at: 0)
            await scenario.account.fail(503)
            await #expect(throws: ProviderFailure.invalidPayload) { try await scenario.collect(at: 1) }
            let study = scenario.prepared.studyIDs[0]
            let failing = try #require(try await Self.collection(study, on: app).first)
            #expect(failing.state == .knownFailure && failing.failure == .providerError)
            #expect(failing.history == .failing && failing.acceptedThrough == scenario.base)
            let connection = try await scenario.status(on: app)
            #expect(connection.history == .failing && connection.acceptedThrough == scenario.base)
            // The feed itself is fine, and it says so.
            #expect(connection.attempt?.outcome == .accepted)

            try await scenario.run(at: 100)
            let complete = try #require(try await Self.collection(study, on: app).first)
            #expect(complete.state == .noDataYet && complete.failure == nil && complete.history == .complete)
        }
    }

    /// A closed study waits for nothing. An enrollment that ended waits for late data until its study closes.
    @Test
    func onlyAClosedStudyStopsWaitingForLateData() async throws {
        try await TestApp.withApp { app, _ in
            let scenario = try await WithingsAccountFixture.prepare(on: app)
            try await scenario.run(at: 0)
            let studies = scenario.prepared.studyIDs
            #expect(try await Self.collection(studies[0], on: app).first?.history == .loading)
            try await StudyLifecycleFixture.closeDataCollection(studies[0], on: app.db)
            let closed = try #require(try await Self.collection(studies[0], on: app, at: Date().addingTimeInterval(3600)).first)
            #expect(closed.state == .noDataYet && closed.failure == nil && closed.history == nil && closed.acceptedThrough == nil)
            #expect(try await Self.collection(studies[1], on: app).first?.history == .loading)

            try await scenario.endEnrollments(on: app)
            let later = Date().addingTimeInterval(90 * 86_400)
            let ended = try #require(try await Self.collection(studies[1], on: app, at: later).first)
            #expect(ended.state == .delayed && ended.history == .loading)
            try await StudyLifecycleFixture.closeDataCollection(studies[1], on: app.db)
            let final = try #require(try await Self.collection(studies[1], on: app, at: later).first)
            #expect(final.state == .noDataYet && final.failure == nil && final.history == nil)
        }
    }

    /// The failure explains why nothing arrives. Nothing is loading or retrying until the participant acts.
    @Test
    func aConnectionThatCannotCollectReportsNoLoadingHistory() async throws {
        try await TestApp.withApp { app, _ in
            let scenario = try await WithingsAccountFixture.prepare(on: app)
            try await scenario.run(at: 0)
            await scenario.account.fail(401)
            await #expect(throws: ProviderFailure.reauthorizationRequired) { try await scenario.collect(at: 1) }
            await scenario.authorization.setRefreshFailure(ProviderFailure.reauthorizationRequired)
            await #expect(throws: ProviderFailure.reauthorizationRequired) { try await scenario.collect(at: 100) }
            try await ProviderFixture.refreshAnotherLink(on: app.db)
            await #expect(throws: ProviderFailure.reauthorizationRequired) { try await scenario.collect(at: 300) }
            #expect(try await scenario.status(on: app).history == nil)
            let window = try #require(try await Self.collection(scenario.prepared.studyIDs[0], on: app).first)
            #expect(window.state == .knownFailure && window.failure == .reauthorizationRequired && window.history == nil)

            #expect(try await scenario.reconnect(on: app).history == .loading)
            #expect(try await scenario.disconnect(on: app).history == nil)
            let disconnected = try #require(try await Self.collection(scenario.prepared.studyIDs[0], on: app).first)
            #expect(disconnected.failure == .providerDisconnected && disconnected.history == nil)

            for study in 0...1 { try await scenario.withdraw(study, on: app) }
            let withdrawn = try await scenario.status(on: app)
            #expect(withdrawn.history == nil && withdrawn.acceptedThrough == nil)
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
