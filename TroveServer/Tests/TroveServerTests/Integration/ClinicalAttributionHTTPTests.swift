//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Crypto
import Foundation
import SQLKit
import Testing
import TroveAPIServer
@testable import TroveServer
import VaporTesting


/// A device submits an accepted record again for a study that joined later, through the ordinary event route.
struct ClinicalAttributionHTTPTests {
    @Test
    func resubmissionSurvivesDatabaseReopeningAndWithdrawalWithoutRestoringAccess() async throws {
        let validator = ClinicalEventBatchTests.validator()
        try await TestApp.withApp(token: .participant(subject: "test-participant"), validator: validator) { app, token in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            let bytes = try LocalPointEventFixture.bytes(source: fixture.source)
            let original = try await Self.accept(bytes, study: 0, fixture: fixture, token: token, on: app)
            let added = try await Self.accept(bytes, study: 1, fixture: fixture, token: token, on: app)
            #expect(added.eventId == original.eventId)
            #expect(added.targetIntentSHA256 != original.targetIntentSHA256)
            try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                _ = try await app.grove[ParticipantEnrollmentService.self].withdraw(enrollmentId: fixture.enrollmentIDs[1])
            }
            try await TestDatabase.withRestartedApplication(app) { reopened in
                try await configureServices(
                    for: reopened,
                    storageProvider: InMemoryObjectStorageProvider(),
                    validator: ClinicalEventBatchTests.validator(),
                    sourceKeyring: TestApp.sourceKeyring()
                )
                _ = try await TestApp.configureTransport(for: reopened)
                #expect(try await Self.accept(bytes, study: 1, fixture: fixture, token: token, on: reopened) == added)
                #expect(try await Self.lookup(bytes, study: 0, fixture: fixture, token: token, on: reopened) == original)
                #expect(try await Self.lookup(bytes, study: 1, fixture: fixture, token: token, on: reopened) == added)
                let store = ClinicalEventStore(database: reopened.db)
                #expect(try await store.effectiveGrantCount(studyID: fixture.studyIDs[0]) == 1)
                #expect(try await store.effectiveGrantCount(studyID: fixture.studyIDs[1]) == 0)
            }
        }
    }

    @Test(arguments: ["urn:uuid:patient", "urn:uuid:absent"])
    func invalidOutputCannotPartiallyGrantOtherTargets(output: String) async throws {
        let validator = ClinicalEventBatchTests.validator()
        try await TestApp.withApp(token: .participant(subject: "test-participant"), validator: validator) { app, token in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            let bytes = try LocalPointEventFixture.bytes(source: fixture.source)
            _ = try await Self.accept(bytes, study: 0, fixture: fixture, token: token, on: app)
            var submission = try Self.submission(bytes, study: 1, fixture: fixture)
            submission.targets[0].outputFullUrls.append(output)
            let candidate = submission
            try await app.test(.POST, Self.path(fixture, "events"), beforeRequest: {
                $0.bearerAuth(token)
                $0.sourceInstallation(fixture.installationID)
                try $0.encodeJSONBody(candidate)
            }) { #expect($0.status == .forbidden) }
            #expect(try await ClinicalEventStore(database: app.db).effectiveGrantCount(studyID: fixture.studyIDs[1]) == 0)
            let sql = try #require(app.db as? any SQLDatabase)
            let row = try #require(try await sql.raw("SELECT COUNT(*) AS count FROM clinical_attribution_commands").first())
            #expect(try row.decode(column: "count", as: Int.self) == 0)
        }
    }
}


extension ClinicalAttributionHTTPTests {
    private static func path(_ fixture: ClinicalEventStoreTests.Fixture, _ route: String) -> String {
        "\(apiBasePath)/participant/sources/\(fixture.source.id)/\(route)"
    }

    private static func submission(
        _ bytes: Data, study: Int, fixture: ClinicalEventStoreTests.Fixture
    ) throws -> Components.Schemas.EventSubmission {
        var submission = try ClinicalEventBatchTests.submission(bytes, fixture: fixture)
        submission.targets = [submission.targets[study]]
        return submission
    }

    private static func accept(
        _ bytes: Data, study: Int, fixture: ClinicalEventStoreTests.Fixture, token: String?, on app: Application
    ) async throws -> Components.Schemas.EventReceipt {
        try await send(submission(bytes, study: study, fixture: fixture), route: "events", fixture: fixture, token: token, on: app)
    }

    private static func lookup(
        _ bytes: Data, study: Int, fixture: ClinicalEventStoreTests.Fixture, token: String?, on app: Application
    ) async throws -> Components.Schemas.EventReceipt {
        let event = try FHIRPointProjection.project(validatedBytes: bytes, validatorIdentity: "test-framing-only")
        let request = Components.Schemas.EventReceiptLookup(
            producerEventIdentifier: .init(system: event.eventIdentifierSystem, value: event.eventIdentifierValue),
            payloadSHA256: SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined(),
            targets: try submission(bytes, study: study, fixture: fixture).targets
        )
        return try await send(request, route: "event-receipts/lookup", fixture: fixture, token: token, on: app)
    }

    private static func send(
        _ body: some Encodable & Sendable, route: String, fixture: ClinicalEventStoreTests.Fixture, token: String?, on app: Application
    ) async throws -> Components.Schemas.EventReceipt {
        var receipt: Components.Schemas.EventReceipt?
        try await app.test(.POST, path(fixture, route), beforeRequest: {
            $0.bearerAuth(token)
            $0.sourceInstallation(fixture.installationID)
            try $0.encodeJSONBody(body)
        }) { response in
            try #require(response.status == .ok)
            receipt = try response.content.decode(Components.Schemas.EventReceipt.self)
        }
        return try #require(receipt)
    }
}
