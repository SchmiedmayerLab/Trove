// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import GroveFHIRContract
import GroveProviderFHIR
import SQLKit
import Testing
import TroveAPITypes
@testable import TroveServer
import Vapor
import VaporTesting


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
        try #require(try await worker.run(connectionID: prepared.connection.id))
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

    @Test
    func actualInvalidWithingsValueIsRetainedAndExportedAlongsideValidGroup() async throws {
        let groups = FrozenStudyExportTests.groups
        try await TestApp.withApp(token: .researcher(groups: groups), grantorAuthority: FrozenStudyExportTests.live) { app, bearer in
            let authorization = ProviderFixture.Authorization()
            let source = "getmeas:54"
            let canonical = try #require(Profile.groveMobileOxygenSaturation.value?.url.absoluteString)
            let profile = try #require(CollectionObservationProfile(rawValue: canonical))
            let prepared = try await ProviderIngestionFixture.prepare(
                on: app,
                authorization: authorization,
                profile: profile,
                sourceToken: source,
                registration: ProviderFixture.registration(sourceTokens: [source])
            )
            // Type 54 is percent saturation. 97.5% is valid; 101% exceeds the exact Grove quantity domain.
            let upstream = ProviderIngestionFixture.Upstream(measuredAt: Date().addingTimeInterval(-30), measureType: 54, values: [975, 1010])
            let worker = try ProviderIngestionFixture.worker(
                on: app, prepared: prepared, authorization: authorization, upstream: upstream, validator: ClinicalEventBatchTests.validator()
            )
            try #require(try await worker.run(connectionID: prepared.connection.id))
            #expect(await upstream.requests == 1)
            let expected = Components.Schemas.StudyOmissionCount(
                profile: canonical, sourceTypeIdentifier: source, kind: .recordRefused, code: "provider-omission.invalid-value", count: 1
            )
            let omission = try await Self.verifyInvalidValueRetention(prepared, expected: expected, on: app)
            try await Self.verifyInvalidValueExport(prepared, omission: omission, expected: expected, on: app, bearer: bearer)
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
    private static func verifyInvalidValueRetention(
        _ prepared: ProviderIngestionFixture.Prepared, expected: Components.Schemas.StudyOmissionCount, on app: Application
    ) async throws -> UUID {
        let sql = try ProviderSQL.sql(app.db)
        let checkpointQuery: SQLQueryString = "SELECT status, excluded_rows, accepted_through FROM provider_checkpoints WHERE purpose = 'changes'"
        let checkpoint = try #require(try await sql.raw(checkpointQuery).first())
        #expect(try checkpoint.decode(column: "status", as: String.self) == "ready")
        #expect(try checkpoint.decode(column: "excluded_rows", as: Int.self) == 0)
        #expect(try checkpoint.decode(column: "accepted_through", as: Date?.self) != nil)
        let events = try await sql.raw("SELECT raw_bytes FROM clinical_events").all()
        try #require(events.count == 1)
        let event = try #require(events.first)
        let bundle = try #require(JSONSerialization.jsonObject(with: event.decode(column: "raw_bytes", as: Data.self)) as? [String: Any])
        let entries = try #require(bundle["entry"] as? [[String: Any]])
        let observations = entries.compactMap { $0["resource"] as? [String: Any] }.filter { $0["resourceType"] as? String == "Observation" }
        try #require(observations.count == 1)
        let quantity = try #require(observations.first?["valueQuantity"] as? [String: Any])
        #expect(quantity["value"] as? Double == 97.5)
        let grants = try await sql.raw("SELECT study_id FROM study_data_grants").all()
        #expect(grants.count == prepared.studyIDs.count)
        #expect(try Set(grants.map { try $0.decode(column: "study_id", as: UUID.self) }) == Set(prepared.studyIDs))

        let omissions = try await sql.raw("SELECT id, provider_connection_id, source_id FROM collection_omissions").all()
        try #require(omissions.count == 1)
        let omission = try #require(omissions.first)
        #expect(try omission.decode(column: "provider_connection_id", as: UUID.self) == prepared.connection.id)
        #expect(try omission.decode(column: "source_id", as: UUID.self) == prepared.connection.sourceID)
        let targets = try await sql.raw("SELECT study_id FROM collection_omission_targets").all()
        #expect(targets.count == prepared.studyIDs.count)
        #expect(try Set(targets.map { try $0.decode(column: "study_id", as: UUID.self) }) == Set(prepared.studyIDs))
        for study in prepared.studyIDs {
            let page = try await StudyOmissionQuery(database: app.db).page(studyID: study, before: nil, limit: 10)
            try #require(page.total == 1 && page.omissions.count == 1)
            let retained = try #require(page.omissions.first)
            #expect(retained.origin == .providerConnection)
            #expect(retained.record.sourceRecord.value != "12346")
            #expect(retained.record.reasons == [.init(code: expected.code, location: "measure.value")])
            #expect(page.counts == [expected])
        }
        return try omission.decode(column: "id", as: UUID.self)
    }

    private static func verifyInvalidValueExport(
        _ prepared: ProviderIngestionFixture.Prepared,
        omission: UUID,
        expected: Components.Schemas.StudyOmissionCount,
        on app: Application,
        bearer: String?
    ) async throws {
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
            .all()
        try #require(evidence.count == 1)
        let row = try #require(evidence.first)
        let sealed = try JSONDecoder().decode(SealedOrigin.self, from: row.decode(column: "member", as: Data.self))
        #expect(sealed.omissionID == omission)
        #expect(sealed.providerConnectionID == prepared.connection.id)

        let path = "\(apiBasePath)/studies/\(study)/exports/\(id)"
        let execution = try await app.sendRequest(.POST, path + "/execution?background=false") { $0.bearerAuth(bearer) }
        try #require(execution.status == .ok)
        let ready = try FrozenStudyExportTests.manifest(execution)
        #expect(ready.status == .ready && ready.recordCount == 1 && ready.outputCount == 1)
        let download = try await app.sendRequest(.GET, path + "/download") { $0.bearerAuth(bearer) }
        try #require(download.status == .ok)
        let archive = try TarArchiveFixture.extract(Data(download.body.readableBytesView))
        let counts = try #require(archive.entries.first { $0.path == "omission-counts.ndjson" })
        let reasons = try counts.bytes.split(separator: 0x0A).map {
            try JSONDecoder().decode(Components.Schemas.StudyOmissionCount.self, from: Data($0))
        }
        #expect(reasons == [expected])
        let codebook = try #require(archive.entries.first { $0.path == "codebook.json" })
        let body = try #require(JSONSerialization.jsonObject(with: codebook.bytes) as? [String: Any])
        let summary = try #require(body["omissions"] as? [String: Any])
        #expect(summary["distinctOmittedRecordCount"] as? Int == 1)
        #expect(summary["path"] as? String == counts.path)
        let embedded = try #require(archive.entries.last)
        let manifest = try #require(JSONSerialization.jsonObject(with: embedded.bytes) as? [String: Any])
        let capture = try #require(manifest["capture"] as? [String: Any])
        let capturedSummary = try #require(capture["omissions"] as? [String: Any])
        #expect(capturedSummary["distinctOmittedRecordCount"] as? Int == 1)
        #expect(capturedSummary["path"] as? String == counts.path)
    }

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
