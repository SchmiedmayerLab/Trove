//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Fluent
import FluentSQLiteDriver
import Foundation
import SQLKit
import Testing
import TroveAPIServer
@testable import TroveServer
import VaporTesting


struct StudyDataBoundaryTests {
    @Test
    func observationQueryDisclosesOnlyMatchingRecords() async throws {
        try await TestApp.withApp(token: StudyDataFixture.reader) { app, bearer in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            let event = try await StudyDataFixture.accept(fixture, on: app)
            let output = try #require(event.outputs.first)
            let path = "\(apiBasePath)/studies/\(fixture.studyIDs[0])/data"
            for (repository, count) in [(fixture.source.repositoryKind.rawValue, 1), ("withings", 0)] {
                var url = URLComponents()
                url.path = path
                url.queryItems = [
                    .init(name: "sourceRepository", value: repository),
                    .init(name: "codeSystem", value: output.codeSystem),
                    .init(name: "code", value: output.code)
                ]
                try await app.test(.GET, #require(url.string), beforeRequest: { $0.bearerAuth(bearer) }) {
                    #expect($0.status == .ok)
                    let page = try $0.content.decode(Components.Schemas.StudyDataPage.self)
                    #expect(page.records.count == count)
                }
            }
            try await app.test(.GET, path + "?code=\(output.code)", beforeRequest: { $0.bearerAuth(bearer) }) {
                #expect($0.status == .badRequest)
                #expect(!$0.body.string.contains("bundleBase64"))
            }
            #expect(try await StudyDataFixture.disclosureCount(on: app.db) == 2)
        }
    }

    @Test
    func observationCodingLimitsUseDecodedUTF8Bytes() async throws {
        struct Request {
            let system: String
            let code: String
            let accepted: Bool
        }

        try await TestApp.withApp(token: StudyDataFixture.reader) { app, bearer in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            let code = String(repeating: "é", count: 256)
            // An absolute URI retains its own escapes after the query string is decoded.
            let system = "https://example.test/" + String(repeating: "%C3%A9", count: 81) + "abcde"
            try #require(code.utf8.count == 512 && system.utf8.count == 512)
            let requests = [
                Request(system: system, code: code, accepted: true),
                Request(system: system, code: code + "x", accepted: false),
                Request(system: system + "x", code: code, accepted: false),
                Request(system: "https://example.test/café", code: code, accepted: false)
            ]
            for request in requests {
                var url = URLComponents()
                url.path = "\(apiBasePath)/studies/\(fixture.studyIDs[0])/data"
                url.queryItems = [.init(name: "codeSystem", value: request.system), .init(name: "code", value: request.code)]
                try await app.test(.GET, #require(url.string), beforeRequest: { $0.bearerAuth(bearer) }) {
                    if request.accepted {
                        try #require($0.status == .ok)
                        #expect(try $0.content.decode(Components.Schemas.StudyDataPage.self).records.isEmpty)
                    } else {
                        #expect($0.status == .badRequest)
                        #expect(!$0.body.string.contains("bundleBase64"))
                    }
                }
            }
            #expect(try await StudyDataFixture.disclosureCount(on: app.db) == 1)
        }
    }

    @Test
    func allSourceObservationsIdentifyEachRegisteredRepository() async throws {
        try await TestApp.withApp(token: StudyDataFixture.reader) { app, bearer in
            let fixture = try await Self.admitHealthKitAndWithings(on: app)
            let path = "\(apiBasePath)/studies/\(fixture.studyIDs[0])/data"
            try await app.test(.GET, path + "?observationsOnly=true", beforeRequest: { $0.bearerAuth(bearer) }) { response in
                #expect(response.status == .ok)
                let page = try response.content.decode(Components.Schemas.StudyDataPage.self)
                try #require(page.records.count == 2)
                let expected: [Components.Schemas.StudyDataSourceRepository: CollectionObservationProfile] = [
                    .healthkit: .heartRate,
                    .withings: .bodyWeight
                ]
                for (repository, profile) in expected {
                    let record = try #require(page.records.first { $0.sourceRepository == repository })
                    #expect(record.outputs.count == 1)
                    #expect(record.outputs.first?.sourceProfiles.contains(profile.rawValue) == true)
                }
                #expect(!response.body.string.lowercased().contains(fixture.source.id.uuidString.lowercased()))
            }
            try await app.test(.GET, path, beforeRequest: { $0.bearerAuth(bearer) }) { response in
                #expect(response.status == .ok)
                let page = try response.content.decode(Components.Schemas.StudyDataPage.self)
                #expect(page.records.count == 2)
                #expect(!response.body.string.contains("sourceRepository"))
                for record in page.records {
                    #expect(record.sourceRepository == nil)
                    #expect(record.outputs.count == 1)
                    let resources = try StudyDataFixture.resources(record)
                    #expect(resources.filter { $0["resourceType"] as? String == "Observation" }.count == 1)
                }
            }
            #expect(try await StudyDataFixture.disclosureCount(on: app.db) == 2)
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["TROVE_TEST_POSTGRES_PORT"] == nil, "Uses an isolated SQLite corruption fixture"))
    func staleObservationCodingCannotDiscloseRetainedData() async throws {
        try await TestApp.withApp(token: StudyDataFixture.reader) { app, bearer in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            let event = try await StudyDataFixture.accept(fixture, on: app)
            let output = try #require(event.outputs.first)
            let study = fixture.studyIDs[0]
            let query = StudyDataQuery(database: app.db)
            let original = try await query.page(studyID: study)
            let stored = try #require(original.outputs.first)
            try #require(original.outputs.map(\.fullURL) == [output.fullURL])
            let staleCode = "synthetic-stale-index-code"
            try #require(staleCode != output.code)
            try await Self.replaceIndexedCode(staleCode, node: stored.nodeID, on: app.db)

            let coding = StudyDataQuery.ObservationFilter.Coding(system: output.codeSystem, code: staleCode)
            let indexed = try await query.page(studyID: study, filter: .init(coding: coding))
            try #require(indexed.outputs == [stored])
            let sql = try #require(app.db as? any SQLDatabase)
            let retained = try #require(try await sql.raw("""
                SELECT raw_bytes, raw_sha256 FROM clinical_events WHERE id = \(bind: stored.eventID)
                """)
                .first())
            try #require(try retained.decode(column: "raw_bytes", as: Data.self) == event.rawBytes)
            try #require(try retained.decode(column: "raw_sha256", as: String.self) == FHIRValidationClient.digest(event.rawBytes))

            var url = URLComponents()
            url.path = "\(apiBasePath)/studies/\(study)/data"
            url.queryItems = [.init(name: "codeSystem", value: coding.system), .init(name: "code", value: coding.code)]
            try await app.test(.GET, #require(url.string), beforeRequest: { $0.bearerAuth(bearer) }) { response in
                #expect(response.status == .internalServerError)
                #expect(response.headers.first(name: .cacheControl) == "no-store")
                let body = response.body.string
                let problem = try JSONDecoder().decode(Components.Schemas.ProblemDetails.self, from: Data(body.utf8))
                #expect(problem.status == 500 && problem.detail == "An unexpected error occurred")
                #expect(!body.contains("bundleBase64"))
                #expect(!body.contains("Study data integrity check failed"))
                #expect(!body.contains(staleCode) && !body.contains(output.fullURL))
            }
            #expect(try await StudyDataFixture.disclosureCount(on: app.db) == 0)
        }
    }

    @Test
    func capacityFailureHasNoPartialDisclosureAndSmallerPagesRemainUsable() async throws {
        try await TestApp.withApp(token: StudyDataFixture.reader) { app, bearer in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            for index in 1...7 {
                try await StudyDataFixture.accept(fixture, on: app, sequence: UInt64(index), recordID: "large-\(index)", noteBytes: 3 * 1024 * 1024)
            }
            let path = "\(apiBasePath)/studies/\(fixture.studyIDs[0])/data"
            try await app.test(.GET, path + "?limit=7", beforeRequest: { $0.bearerAuth(bearer) }) {
                #expect($0.status == .serviceUnavailable)
                #expect(!$0.body.string.contains("bundleBase64"))
                #expect($0.body.string.contains("response limit"))
            }
            #expect(try await StudyDataFixture.disclosureCount(on: app.db) == 0)
            try await app.test(.GET, path + "?limit=1", beforeRequest: { $0.bearerAuth(bearer) }) {
                #expect($0.status == .ok)
                #expect($0.body.readableBytes <= StudyDataExportStore.maximumResponseBytes)
                let page = try $0.content.decode(Components.Schemas.StudyDataPage.self)
                #expect(page.records.count == 1 && page.nextBefore != nil)
                #expect(try await StudyDataFixture.disclosureCount(on: app.db) == 1)
            }
        }
    }

    @Test
    func overlappingConsentRevisionsExportOneMeasurementWithBothHistoricalProtocols() async throws {
        try await TestApp.withApp(token: StudyDataFixture.reader) { app, bearer in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            let event = try await StudyDataFixture.accept(fixture, on: app)
            let receipt = try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                try await ClinicalEventStore(database: app.db).accept(
                    event, sourceID: fixture.source.id, targets: fixture.targets(for: event), installation: fixture.installation
                )
            }
            try await StudyDataQueryTests.addHistoricalGrant(fixture: fixture, receipt: receipt, on: app, outputs: event.outputs.map(\.fullURL))
            try await app.test(.GET, "\(apiBasePath)/studies/\(fixture.studyIDs[0])/data", beforeRequest: { $0.bearerAuth(bearer) }) {
                #expect($0.status == .ok)
                let page = try $0.content.decode(Components.Schemas.StudyDataPage.self)
                #expect(page.records.count == 1 && page.records[0].outputs.count == 1)
                let resources = try StudyDataFixture.resources(#require(page.records.first))
                #expect(resources.filter { $0["resourceType"] as? String == "Observation" }.count == 1)
                let versions = resources.filter { $0["resourceType"] as? String == "PlanDefinition" }.compactMap { $0["version"] as? String }
                #expect(Set(versions) == ["1", "2"])
                let provenance = try #require(resources.first { $0["resourceType"] as? String == "Provenance" && $0["policy"] != nil })
                #expect((provenance["entity"] as? [Any])?.count == 2)
            }
        }
    }

    @Test
    func unknownAndOtherStudyCursorsCannotReadData() async throws {
        try await TestApp.withApp(token: StudyDataFixture.reader) { app, bearer in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            try await StudyDataFixture.accept(fixture, on: app)
            let first = try await StudyDataQuery(database: app.db).page(studyID: fixture.studyIDs[0])
            let node = try #require(first.outputs.first).nodeID
            let original = try #require(try await Study.find(fixture.studyIDs[0], on: app.db))
            let separate = try await StudyFixtures.createStudy(on: app.db, groupId: original.$group.id)
            for cursor in [node, UUID()] {
                try await app.test(.GET, "\(apiBasePath)/studies/\(try separate.requireID())/data?before=\(cursor)", beforeRequest: {
                    $0.bearerAuth(bearer)
                }) { #expect($0.status == .badRequest) }
            }
            #expect(try await StudyDataFixture.disclosureCount(on: app.db) == 0)
        }
    }
}


extension StudyDataBoundaryTests {
    private static func admitHealthKitAndWithings(on app: Application) async throws -> ClinicalEventStoreTests.Fixture {
        let sourceToken = "getmeas:1"
        let registration = try ProviderFixture.registration(sourceTokens: [sourceToken])
        try await ProviderRegistrationStore(database: app.db).configure(
            registration, approved: true, audit: ClinicalEventStoreTests.researcher.auditContext
        )
        let window = CollectionMeasurementWindow(
            calendar: .gregorian, timeZone: "UTC", start: .absolute(.init(_type: .absolute, date: Date().addingTimeInterval(-3600)))
        )
        let requirements: [CollectionRequirement] = [
            .init(profile: CollectionObservationProfile.heartRate.rawValue, sourceKind: .participantApp, measurementWindow: window),
            .init(
                profile: CollectionObservationProfile.bodyWeight.rawValue,
                sourceKind: .serverWorker,
                measurementWindow: window,
                providerRegistrationID: registration.id,
                sourceTypeIdentifier: sourceToken
            )
        ]
        let fixture = try await ClinicalEventStoreTests.prepare(on: app, requirements: [requirements, []])
        try await StudyDataFixture.accept(fixture, on: app, studies: [0])

        let authorization = ProviderFixture.Authorization()
        let connections = try ProviderFixture.service(on: app, authorization: authorization)
        let connection = try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
            let intent = try await connections.start(registrationID: registration.id, redirectID: "native")
            return try await connections.complete(id: intent.id, state: ProviderFixture.state(intent), code: "synthetic-code")
        }
        let prepared = ProviderIngestionFixture.Prepared(
            connection: connection, enrollmentIDs: [fixture.enrollmentIDs[0]], studyIDs: [fixture.studyIDs[0]], vault: connections.vault
        )
        let upstream = ProviderIngestionFixture.Upstream(measuredAt: Date().addingTimeInterval(-30))
        let worker = try ProviderIngestionFixture.worker(
            on: app, prepared: prepared, authorization: authorization, upstream: upstream, validator: ClinicalEventBatchTests.validator()
        )
        try #require(try await worker.run(connectionID: connection.id, sourceToken: sourceToken))
        return fixture
    }

    /// Changes only the synthetic index row. Restore the append-only trigger before committing.
    private static func replaceIndexedCode(_ code: String, node: UUID, on database: any Database) async throws {
        try await database.transaction { transaction in
            try #require(transaction is any SQLiteDatabase)
            let sql = try #require(transaction as? any SQLDatabase)
            let trigger = "clinical_point_facts_no_update"
            let row = try #require(try await sql.raw("""
                SELECT sql FROM sqlite_master WHERE type = 'trigger' AND name = \(bind: trigger)
                """)
                .first())
            let definition = try row.decode(column: "sql", as: String.self)
            try await sql.raw("DROP TRIGGER \(ident: trigger)").run()
            try await sql.raw("UPDATE clinical_point_facts SET code = \(bind: code) WHERE node_id = \(bind: node)").run()
            try await sql.raw("\(unsafeRaw: definition)").run()
        }
    }
}
