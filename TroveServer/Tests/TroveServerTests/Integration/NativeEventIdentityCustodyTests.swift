// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import OpenAPIRuntime
import SQLKit
import Testing
@testable import TroveServer
import VaporTesting


struct NativeEventIdentityCustodyTests {
    @Test
    func retainsEachExactRepresentationAuthorityAcrossReplay() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            let original = try LocalPointEventFixture.bytes(source: fixture.source)
            let alternate = original + Data([0x20])
            let targets = try fixture.targets(for: FHIRPointProjection.project(validatedBytes: original, validatorIdentity: "fixture"))
            let official = ClinicalEventBatchTests.validator()
            let officialOnly = TestApp.clinicalService(database: app.db, validator: official)
            let router = try NativeQualificationFixture.router { $0.json == original ? .valid : nil }
            let service = ClinicalEventService(database: app.db, validator: official, recordings: officialOnly.recordings, eventRouter: router)
            try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                func submit(_ bytes: Data, using service: ClinicalEventService) async throws -> ClinicalEventReceipt {
                    try await service.accept(body: HTTPBody(bytes), sourceID: fixture.source.id, targets: targets, installation: fixture.installation)
                }
                let first = try await submit(original, using: service)
                let second = try await submit(alternate, using: service)
                let replay = try await submit(original, using: officialOnly)
                #expect(replay == first && second.eventID == first.eventID)
                #expect(first.payloadSHA256 == FHIRValidationClient.digest(original))
                #expect(second.payloadSHA256 == FHIRValidationClient.digest(alternate))
                let sql = try #require(app.db as? any SQLDatabase)
                let rows = try await sql.raw("""
                    SELECT e.raw_bytes AS first_bytes, e.validator_identity AS first_identity,
                        r.raw_bytes AS second_bytes, r.validator_identity AS second_identity
                    FROM clinical_events e JOIN clinical_event_representations r ON r.event_id = e.id
                    WHERE e.id = \(bind: first.eventID) AND e.raw_sha256 = \(bind: first.payloadSHA256)
                        AND r.raw_sha256 = \(bind: second.payloadSHA256)
                    """)
                    .all()
                #expect(rows.count == 1)
                let row = try #require(rows.first)
                #expect(try row.decode(column: "first_bytes", as: Data.self) == original)
                #expect(try row.decode(column: "second_bytes", as: Data.self) == alternate)
                #expect(try row.decode(column: "first_identity", as: String.self) == NativeQualificationFixture.identity)
                #expect(try row.decode(column: "second_identity", as: String.self) == official.requireIdentity())
            }
        }
    }
}
