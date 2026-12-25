//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import GroveFHIRContract
import GroveSensorKitFHIR
import SQLKit
import Testing
import TroveAPITypes
@testable import TroveServer
import VaporTesting


/// A SensorKit sleep session's own identifier, admitted under the source's sleep-session system and read back exactly.
struct SleepSessionIdentifierCustodyTests {
    @Test
    func sessionIdentifierSurvivesRetryAndReachesOnlyTheAuthorizedStudyExport() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await Self.prepare(on: app)
            let registered = try Components.Schemas.ParticipantSource(fixture.source)
            let system = try registered.sleepSessionIdentifierSystem().rawValue
            let bytes = try await Self.bytes(FHIRSleepSessionIdentifierTests.uppercase, system: system, source: fixture.source)
            let event = try FHIRPointProjection.project(validatedBytes: bytes, validatorIdentity: "test-only")
            #expect(event.sleepSessionIdentifiers == [.init(system: system, value: FHIRSleepSessionIdentifierTests.uppercase)])
            let targets = fixture.targets(for: event, studies: [0])
            try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                let store = ClinicalEventStore(database: app.db)
                let receipt = try await store.accept(event, sourceID: fixture.source.id, targets: targets, installation: fixture.installation)
                let replay = try await store.accept(event, sourceID: fixture.source.id, targets: targets, installation: fixture.installation)
                #expect(receipt == replay)
                try await ClinicalEventStoreTests.expectRows(events: 1, nodes: event.nodes.count, facts: 1, grants: 1, on: app.db)

                // The same record version restating its identifier in another case is different evidence, not a retry.
                let lowercased = try FHIRPointProjection.project(validatedBytes: Data(String(decoding: bytes, as: UTF8.self)
                    .replacingOccurrences(of: FHIRSleepSessionIdentifierTests.uppercase, with: FHIRSleepSessionIdentifierTests.uppercase.lowercased())
                    .utf8), validatorIdentity: "test-only")
                #expect(lowercased.eventIdentifierValue == event.eventIdentifierValue && lowercased.rawBytes != bytes)
                await #expect {
                    try await store.accept(lowercased, sourceID: fixture.source.id, targets: targets, installation: fixture.installation)
                } throws: { ($0 as? ServerError)?.status.code == 409 }
                try await ClinicalEventStoreTests.expectRows(events: 1, nodes: event.nodes.count, facts: 1, grants: 1, on: app.db)
                let sql = try #require(app.db as? any SQLDatabase)
                let row = try #require(try await sql.raw("SELECT raw_bytes FROM clinical_events WHERE id = \(bind: receipt.eventID)").first())
                #expect(try row.decode(column: "raw_bytes", as: Data.self) == bytes)
            }

            try await Self.expectExports(system: system, fixture: fixture, app: app)
        }
    }

    @Test(arguments: ["foreign-system", "native-record-system"])
    func identifiersOutsideTheSourceSystemsAreRefused(kind: String) async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await Self.prepare(on: app)
            let native = try Components.Schemas.ParticipantSource(fixture.source).nativeRecordIdentifierSystem().rawValue
            // An uppercase session identifier cannot pass as a native record UUID either.
            let system = kind == "foreign-system" ? "https://foreign.example/sensorkit-sleep-session" : native
            let bytes = try await Self.bytes(FHIRSleepSessionIdentifierTests.uppercase, system: system, source: fixture.source)
            let event = try FHIRPointProjection.project(validatedBytes: bytes, validatorIdentity: "test-only")
            try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                await #expect {
                    try await ClinicalEventStore(database: app.db).accept(
                        event, sourceID: fixture.source.id, targets: fixture.targets(for: event), installation: fixture.installation
                    )
                } throws: { ($0 as? ServerError)?.status.code == 403 }
            }
            try await ClinicalEventStoreTests.expectRows(events: 0, nodes: 0, facts: 0, grants: 0, on: app.db)
        }
    }

    @Test
    func onlyTheSensorKitStoreOwnsItsSleepSessionSystem() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await Self.prepare(on: app)
            let system = try Components.Schemas.ParticipantSource(fixture.source).sleepSessionIdentifierSystem().rawValue
            let lowercase = FHIRSleepSessionIdentifierTests.uppercase.lowercased()
            let event = try FHIRPointProjection.project(
                validatedBytes: await Self.bytes(lowercase, system: system, source: fixture.source), validatorIdentity: "test-only"
            )
            try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                let healthKit = try await app.grove[SourceBindingService.self].registerSource(registrationID: UUID(), repositoryKind: .healthKit)
                #expect(try !FHIRNativeRecordIdentifiers.areRegistered(in: event, to: healthKit))
                #expect(try FHIRNativeRecordIdentifiers.areRegistered(in: event, to: fixture.source))
                _ = try await ClinicalEventStore(database: app.db).accept(
                    event, sourceID: fixture.source.id, targets: fixture.targets(for: event), installation: fixture.installation
                )
            }
            try await ClinicalEventStoreTests.expectRows(events: 1, nodes: event.nodes.count, facts: 1, grants: 2, on: app.db)
        }
    }

    @Test
    func recordUUIDUnderTheNativeRecordSystemIsStillAdmitted() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await Self.prepare(on: app)
            let native = try Components.Schemas.ParticipantSource(fixture.source).nativeRecordIdentifierSystem().rawValue
            let bytes = try await Self.bytes(nil, system: native, source: fixture.source, record: true)
            let event = try FHIRPointProjection.project(validatedBytes: bytes, validatorIdentity: "test-only")
            #expect(event.sleepSessionIdentifiers.map(\.system) == [native])
            try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                _ = try await ClinicalEventStore(database: app.db).accept(
                    event, sourceID: fixture.source.id, targets: fixture.targets(for: event), installation: fixture.installation
                )
            }
            try await ClinicalEventStoreTests.expectRows(events: 1, nodes: event.nodes.count, facts: 1, grants: 2, on: app.db)
        }
    }
}


extension SleepSessionIdentifierCustodyTests {
    private static func prepare(on app: Application) async throws -> ClinicalEventStoreTests.Fixture {
        let definition = try #require(SensorKitCatalog.current.entries.first { $0.structuredContract == .sleepSession }?.implementedOutput)
        let window = CollectionMeasurementWindow(
            calendar: .gregorian, timeZone: "UTC", start: .absolute(.init(_type: .absolute, date: Date().addingTimeInterval(-3600)))
        )
        let requirement = try CollectionRequirement(
            profile: #require(definition.observation?.primaryProfile),
            sourceKind: .participantApp,
            measurementWindow: window,
            sourceTypeIdentifier: definition.sourceToken
        )
        return try await ClinicalEventStoreTests.prepare(on: app, requirements: [[requirement], [requirement]], repositoryKind: .sensorKit)
    }

    /// A sleep session from the last few minutes; `record` discloses the record UUID under `system` instead of a session identifier.
    private static func bytes(_ identifier: String?, system: String, source: SourceBinding, record: Bool = false) async throws -> Data {
        var options = SensorKitFHIRExporter.Options()
        if record {
            options.nativeIdentifier = .authorized(system: try IdentifierSystem(system))
        } else {
            options.sleepSessionIdentifier = .authorized(system: try IdentifierSystem(system))
        }
        let end = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970) - 60)
        let session = SensorKitSleepSessionRecord(
            sourceRecordID: SensorKitSourceRecordID(UUID()),
            session: DateInterval(start: end.addingTimeInterval(-600), end: end),
            nativeSessionIdentifier: identifier
        )
        return try await FHIRSensorKitFixture.bytes(.sleepSession(session), source: source, options: options, at: Date())
    }

    /// The authorized study's export states the session identifier exactly; the other study receives nothing.
    private static func expectExports(system: String, fixture: ClinicalEventStoreTests.Fixture, app: Application) async throws {
        let bearer = try await StudyRecordingFixture.readerToken()
        let authorized = try await page(study: fixture.studyIDs[0], app: app, bearer: bearer)
        let record = try #require(authorized.records.first)
        #expect(authorized.records.count == 1)
        let observation = try #require(try StudyDataFixture.resources(record).first { $0["resourceType"] as? String == "Observation" })
        let exported = (observation["identifier"] as? [[String: Any]] ?? []).filter { $0["system"] as? String == system }
        #expect(exported.count == 1)
        #expect(exported.first?["value"] as? String == FHIRSleepSessionIdentifierTests.uppercase)
        #expect(exported.first?.keys.sorted() == ["system", "value"])

        let unauthorized = try await page(study: fixture.studyIDs[1], app: app, bearer: bearer)
        #expect(unauthorized.records.isEmpty)
        #expect(!String(decoding: try JSONEncoder().encode(unauthorized), as: UTF8.self).contains(FHIRSleepSessionIdentifierTests.uppercase))
    }

    private static func page(study: UUID, app: Application, bearer: String?) async throws -> Components.Schemas.StudyDataPage {
        let response = try await app.testing().sendRequest(.GET, "\(apiBasePath)/studies/\(study)/data", beforeRequest: { $0.bearerAuth(bearer) })
        #expect(response.status == .ok)
        return try response.content.decode(Components.Schemas.StudyDataPage.self)
    }
}
