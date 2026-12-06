// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import GroveProviderFHIR
import SQLKit
import Testing
@testable import TroveServer
import Vapor


struct StudyExportOmissionOriginTests {
    private struct SealedOrigin: Decodable {
        let omissionID: UUID
        let providerConnectionID: UUID
    }

    private static func retainOmission(
        _ prepared: ProviderIngestionFixture.Prepared, authorization: ProviderFixture.Authorization, on app: Application
    ) async throws {
        let upstream = ProviderIngestionFixture.Upstream(measuredAt: Date().addingTimeInterval(-30))
        let worker = try ProviderIngestionFixture.worker(
            on: app,
            prepared: prepared,
            authorization: authorization,
            upstream: upstream,
            validator: ClinicalEventBatchTests.validator(),
            converter: { group, context in
                try ProviderFHIRConverter.convert(group, context: context).map(WithingsConversion.init).map {
                    WithingsConversion(
                        sourceToken: $0.sourceToken,
                        record: nil,
                        omissions: [.init(code: "provider-omission.not-yet-implemented", location: "measure.value")]
                    )
                }
            }
        )
        try #require(try await worker.run(connectionID: prepared.connection.id, sourceToken: "getmeas:1"))
    }

    private static func connectAnotherAccount(
        _ original: ProviderConnectionService.Status, authorization: ProviderFixture.Authorization, on app: Application
    ) async throws {
        let service = try ProviderFixture.service(on: app, authorization: authorization)
        try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
            _ = try await service.disconnect(id: original.id)
            await authorization.setAccount("456")
            let intent = try await service.start(registrationID: original.registrationID, redirectID: "native")
            let replacement = try await service.complete(id: intent.id, state: ProviderFixture.state(intent), code: "synthetic-replacement")
            try #require(replacement.id != original.id && replacement.sourceID == original.sourceID)
        }
    }

    @Test
    func exportKeepsHistoricalWithingsOriginAndRejectsMissingOrigin() async throws {
        let groups = ["/Test Group/researcher", "/Test Group/data-reader", "/Test Group/principal-investigator"]
        try await TestApp.withApp(token: .researcher(groups: groups), grantorAuthority: FrozenStudyExportTests.live) { app, bearer in
            let authorization = ProviderFixture.Authorization()
            let prepared = try await ProviderIngestionFixture.prepare(on: app, authorization: authorization)
            try await Self.retainOmission(prepared, authorization: authorization, on: app)
            let original = prepared.connection
            try await Self.connectAnotherAccount(original, authorization: authorization, on: app)

            let study = prepared.studyIDs[0]
            let sql = try ProviderSQL.sql(app.db)
            let created = try await FrozenStudyExportTests.create(study: study, request: UUID(), app: app, bearer: bearer)
            try #require(created.status == .ok)
            let id = try FrozenStudyExportTests.manifest(created).id.requireId()
            let store = StudyExportCaptureStore(sql: sql)
            let receipt = try await store.receipt(studyID: study, id: id)
            try await store.verifyOmissionEvidence(receipt, scope: ExportScope(receipt.header.scope))
            let evidence = try await sql.raw("""
                SELECT member FROM study_export_capture_members WHERE job_id = \(bind: id) AND kind = 'omission-evidence'
                """)
                .first()
            let row = try #require(evidence)
            let sealed = try JSONDecoder().decode(SealedOrigin.self, from: row.decode(column: "member", as: Data.self))
            #expect(sealed.providerConnectionID == original.id)

            await #expect(throws: (any Error).self) {
                try await sql.raw("""
                    UPDATE collection_omissions SET provider_connection_id = NULL WHERE id = \(bind: sealed.omissionID)
                    """)
                    .run()
            }

            await #expect(throws: (any Error).self) {
                _ = try await Self.seedOriginlessReceipt(copying: sealed.omissionID, on: sql)
            }
            #expect(try await sql.raw("SELECT id FROM collection_omissions").all().count == 1)
            try await store.verifyOmissionEvidence(receipt, scope: ExportScope(receipt.header.scope))
        }
    }

    @Test(.enabled(if: Environment.get("TROVE_TEST_POSTGRES_PORT") == nil, "Exercises SQLite's flexible column storage"))
    func fractionalReasonOrdinalCannotEnterTheEvidence() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            let retained = CollectionOmissionTests.omission(source: fixture.source, consents: [fixture.consentIDs[0]])
            let submitted = try await CollectionOmissionTests.submit([retained], fixture: fixture, on: app)
            try #require(submitted.first?.receipt != nil)
            let sql = try ProviderSQL.sql(app.db)
            let originalRow = try await sql.raw("SELECT id FROM collection_omissions").first()
            let original = try #require(originalRow).decode(column: "id", as: UUID.self)
            let copy = try await Self.seedOriginlessReceipt(copying: original, on: sql)

            await #expect {
                try await sql.raw("""
                    INSERT INTO collection_omission_reasons (omission_id, ordinal, code, location)
                    SELECT \(bind: copy), 0.5, code, location FROM collection_omission_reasons WHERE omission_id = \(bind: original)
                    """)
                    .run()
            } throws: { String(describing: $0).contains("typeof(ordinal)") }
            try await Self.copyReasons(from: original, to: copy, on: sql)
            try await Self.admitCopy(copy, copying: original, study: fixture.studyIDs[0], on: sql)
        }
    }

    @Test
    func targetAdmissionRequiresAReceiptReason() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            let retained = CollectionOmissionTests.omission(source: fixture.source, consents: [fixture.consentIDs[0]])
            let submitted = try await CollectionOmissionTests.submit([retained], fixture: fixture, on: app)
            try #require(submitted.first?.receipt != nil)
            let sql = try ProviderSQL.sql(app.db)
            let originalRow = try await sql.raw("SELECT id FROM collection_omissions").first()
            let original = try #require(originalRow).decode(column: "id", as: UUID.self)
            let reasonless = try await Self.seedOriginlessReceipt(copying: original, on: sql)
            let study = fixture.studyIDs[0]
            let store = StudyExportCaptureStore(sql: sql)
            let watermark = try await store.omissionWatermark(studyID: study)

            await #expect(throws: (any Error).self) {
                try await Self.admitCopy(reasonless, copying: original, study: study, on: sql)
            }
            #expect(try await store.omissionWatermark(studyID: study) == watermark)
            #expect(try await sql.raw("SELECT 1 FROM collection_omission_targets WHERE omission_id = \(bind: reasonless)").all().isEmpty)

            try await Self.copyReasons(from: original, to: reasonless, on: sql)
            try await Self.admitCopy(reasonless, copying: original, study: study, on: sql)
            #expect(try await store.omissionWatermark(studyID: study) == watermark + 1)
        }
    }
}


extension StudyExportOmissionOriginTests {
    private static func seedOriginlessReceipt(copying original: UUID, on sql: any SQLDatabase) async throws -> UUID {
        let copy = UUID()
        try await sql.raw("""
            INSERT INTO collection_omissions (id, source_id, participant_id, omission_id, kind, profile, source_type_identifier,
                record_system, record_value, effective_start, effective_end, content_sha256, received_at)
            SELECT \(bind: copy), source_id, participant_id, \(bind: copy), kind, profile, source_type_identifier,
                record_system, record_value, effective_start, effective_end, content_sha256, received_at
            FROM collection_omissions WHERE id = \(bind: original)
            """)
            .run()
        return copy
    }

    private static func copyReasons(from original: UUID, to copy: UUID, on sql: any SQLDatabase) async throws {
        try await sql.raw("""
            INSERT INTO collection_omission_reasons (omission_id, ordinal, code, location)
            SELECT \(bind: copy), ordinal, code, location FROM collection_omission_reasons WHERE omission_id = \(bind: original)
            """)
            .run()
    }

    private static func admitCopy(_ copy: UUID, copying original: UUID, study: UUID, on sql: any SQLDatabase) async throws {
        let previous = CreateCollectionOmissions.latestAdmission(study: "\(bind: study)")
        try await sql.raw("""
            INSERT INTO collection_omission_targets (omission_id, consent_id, enrollment_id, study_id, participant_id,
                publication_id, revision, accepted_at, admission_ordinal)
            SELECT \(bind: copy), consent_id, enrollment_id, study_id, participant_id, publication_id, revision, accepted_at, (\(previous)) + 1
            FROM collection_omission_targets WHERE omission_id = \(bind: original) AND study_id = \(bind: study)
            """)
            .run()
    }
}
