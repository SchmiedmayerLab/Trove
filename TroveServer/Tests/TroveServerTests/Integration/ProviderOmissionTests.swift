//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Fluent
import FluentPostgresDriver
import FluentSQLiteDriver
import Foundation
import GroveProviderFHIR
import SQLKit
import Testing
import TroveAPITypes
@testable import TroveServer
import Vapor


/// Withings conversion omissions are retained with their consented targets instead of failing the page.
struct ProviderOmissionTests {
    @Test(arguments: [false, true])
    func converterOmissionIsRetainedAndThePageCompletes(keepsRecord: Bool) async throws {
        try await TestApp.withApp { app, _ in
            let authorization = ProviderFixture.Authorization()
            let prepared = try await ProviderIngestionFixture.prepare(on: app, authorization: authorization)
            let upstream = ProviderIngestionFixture.Upstream(measuredAt: Date().addingTimeInterval(-30))
            let worker = try ProviderIngestionFixture.worker(
                on: app,
                prepared: prepared,
                authorization: authorization,
                upstream: upstream,
                validator: ClinicalEventBatchTests.validator(),
                converter: Self.omittingConverter(keepsRecord: keepsRecord)
            )
            #expect(try await worker.run(connectionID: prepared.connection.id))
            let sql = try ProviderSQL.sql(app.db)
            let checkpointQuery: SQLQueryString = "SELECT status, excluded_rows FROM provider_checkpoints WHERE purpose = 'changes'"
            let checkpoint = try #require(try await sql.raw(checkpointQuery).first())
            #expect(try checkpoint.decode(column: "status", as: String.self) == "ready")
            #expect(try checkpoint.decode(column: "excluded_rows", as: Int.self) == 0)
            #expect(try await sql.raw("SELECT id FROM clinical_events").all().count == (keepsRecord ? 1 : 0))
            let omission = try #require(
                try await sql.raw("""
                    SELECT kind, profile, source_type_identifier, record_system, record_value FROM collection_omissions
                    """)
                    .first()
            )
            #expect(try omission.decode(column: "kind", as: String.self) == (keepsRecord ? "fields-omitted" : "record-refused"))
            #expect(try omission.decode(column: "profile", as: String.self) == CollectionObservationProfile.bodyWeight.rawValue)
            #expect(try omission.decode(column: "source_type_identifier", as: String.self) == "getmeas:1")
            #expect(try omission.decode(column: "record_value", as: String.self) != "12345")
            let targets = try await sql.raw("SELECT study_id FROM collection_omission_targets").all()
            #expect(try Set(targets.map { try $0.decode(column: "study_id", as: UUID.self) }) == Set(prepared.studyIDs))
            let page = try await StudyOmissionQuery(database: app.db).page(studyID: prepared.studyIDs[0], before: nil, limit: 10)
            #expect(page.total == 1 && page.omissions.first?.origin == .providerConnection)
            #expect(page.counts.map(\.code) == ["provider-omission.not-yet-implemented"])
        }
    }

    @Test
    func losingTheOmittedRowsWindowLeavesThePageUnacknowledged() async throws {
        try await TestApp.withApp { app, _ in
            let authorization = ProviderFixture.Authorization()
            let now = Date()
            let prepared = try await ProviderIngestionFixture.prepare(
                on: app,
                authorization: authorization,
                measurementStarts: [now.addingTimeInterval(-3600), now.addingTimeInterval(-30)]
            )
            let upstream = ProviderIngestionFixture.Upstream(measuredAt: now.addingTimeInterval(-60))
            let base = try ProviderIngestionFixture.worker(
                on: app,
                prepared: prepared,
                authorization: authorization,
                upstream: upstream,
                validator: ClinicalEventBatchTests.validator(),
                converter: { _, _ in
                    let reason = CollectionOmissionEntry.Reason(code: "provider-omission.not-yet-implemented", location: "measure.value")
                    return [.init(sourceToken: "getmeas:1", record: nil, omissions: [reason])]
                }
            )
            let worker = ProviderIngestionService(
                database: base.database,
                validator: base.validator,
                credentialService: base.credentialService,
                keyring: base.keyring,
                worker: base.worker,
                facts: base.facts,
                limits: base.limits,
                client: ClosingClient(base: base.client, studyID: prepared.studyIDs[0], database: app.db)
            )
            await #expect(throws: ProviderFailure.scopeLost) {
                try await worker.run(connectionID: prepared.connection.id)
            }
            try await Self.expectUnacknowledgedPage(on: ProviderSQL.sql(app.db))
        }
    }

    @Test
    func receiptProviderOriginMustMatchSourceKind() async throws {
        try await TestApp.withApp { app, _ in
            let prepared = try await ProviderIngestionFixture.prepare(on: app, authorization: ProviderFixture.Authorization())
            let worker = prepared.connection
            let native = try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                try await SourceBindingService(database: app.db).registerSource(registrationID: UUID(), repositoryKind: .healthKit)
            }
            let sql = try ProviderSQL.sql(app.db)
            let nativeConnectionID = UUID()
            // All foreign keys match this synthetic connection so the origin check must reject it.
            try await Self.copyConnection(worker.id, as: nativeConnectionID, sourceID: native.id, on: sql)
            let nativeReceipt = UUID()
            let workerReceipt = UUID()
            await #expect {
                try await CollectionOmissionTests.insertReceipt(id: workerReceipt, sourceID: worker.sourceID, on: sql)
            } throws: { Self.isGuardViolation($0) }
            await #expect {
                try await CollectionOmissionTests.insertReceipt(
                    id: nativeReceipt, sourceID: native.id, on: sql, connectionID: nativeConnectionID
                )
            } throws: { Self.isGuardViolation($0) }

            try await CollectionOmissionTests.insertReceipt(id: nativeReceipt, sourceID: native.id, on: sql)
            try await CollectionOmissionTests.insertReceipt(id: workerReceipt, sourceID: worker.sourceID, on: sql, connectionID: worker.id)
            await #expect {
                try await sql.raw("UPDATE collection_omissions SET provider_connection_id = NULL WHERE id = \(bind: workerReceipt)").run()
            } throws: { Self.isGuardViolation($0) }
            await #expect {
                try await sql.raw("""
                    UPDATE collection_omissions SET provider_connection_id = \(bind: nativeConnectionID) WHERE id = \(bind: nativeReceipt)
                    """)
                    .run()
            } throws: { Self.isGuardViolation($0) }
            let rows = try await sql.raw("SELECT id, provider_connection_id FROM collection_omissions").all()
            #expect(rows.count == 2)
            for row in rows {
                let id = try row.decode(column: "id", as: UUID.self)
                #expect(try row.decode(column: "provider_connection_id", as: UUID?.self) == (id == workerReceipt ? worker.id : nil))
            }
        }
    }

    @Test
    func disconnectedProviderConnectionRetainsItsRegistration() async throws {
        try await TestApp.withApp { app, _ in
            let original = try ProviderFixture.registration()
            let replacement = try ProviderFixture.registration()
            let prepared = try await ProviderIngestionFixture.prepare(
                on: app, authorization: ProviderFixture.Authorization(), registration: original
            )
            try await ProviderRegistrationStore(database: app.db).configure(
                replacement, approved: true, audit: ClinicalEventStoreTests.researcher.auditContext
            )
            let sql = try ProviderSQL.sql(app.db)
            let id = prepared.connection.id
            try await sql.raw("UPDATE provider_connections SET status = 'disconnected' WHERE id = \(bind: id)").run()
            let update: SQLQueryString = sql.dialect.name == "sqlite" ? "UPDATE OR REPLACE" : "UPDATE"
            await #expect {
                try await sql.raw("\(update) provider_connections SET registration_id = \(bind: replacement.id) WHERE id = \(bind: id)").run()
            } throws: { Self.isGuardViolation($0) }
            let retained = try #require(try await sql.raw("SELECT registration_id FROM provider_connections WHERE id = \(bind: id)").first())
            #expect(try retained.decode(column: "registration_id", as: UUID.self) == original.id)
        }
    }

    @Test(.enabled(if: Environment.get("TROVE_TEST_POSTGRES_PORT") == nil, "Requires SQLite conflict handling"))
    func sqliteReplaceCannotDisplaceAnotherProviderConnection() async throws {
        try await TestApp.withApp { app, _ in
            let prepared = try await ProviderIngestionFixture.prepare(on: app, authorization: ProviderFixture.Authorization())
            let destination = prepared.connection
            let predecessor = UUID()
            try await app.db.transaction { transaction in
                let sql = try ProviderSQL.sql(transaction)
                try await sql.raw("PRAGMA recursive_triggers = OFF").run()
                try await Self.copyConnection(destination.id, as: predecessor, sourceID: destination.sourceID, on: sql)

                let attempts: [SQLQueryString] = [
                    "UPDATE OR REPLACE provider_connections SET id = \(bind: destination.id) WHERE id = \(bind: predecessor)",
                    "UPDATE provider_connections SET id = \(bind: UUID()) WHERE id = \(bind: predecessor)",
                    """
                    UPDATE OR REPLACE provider_connections
                    SET rowid = (SELECT rowid FROM provider_connections WHERE id = \(bind: destination.id))
                    WHERE id = \(bind: predecessor)
                    """,
                    "UPDATE OR REPLACE provider_connections SET status = 'active' WHERE id = \(bind: predecessor)"
                ]
                for attempt in attempts {
                    await #expect { try await sql.raw(attempt).run() } throws: { Self.isGuardViolation($0) }
                }
                let sourceID = destination.sourceID
                await #expect {
                    try await Self.copyConnection(destination.id, as: UUID(), sourceID: sourceID, on: sql, status: "active", replace: true)
                } throws: { Self.isGuardViolation($0) }
                try await Self.copyConnection(destination.id, as: predecessor, sourceID: destination.sourceID, on: sql, replace: true)
                try await sql.raw("UPDATE provider_connections SET status = 'disconnected' WHERE id = \(bind: destination.id)").run()
                try await sql.raw("UPDATE provider_connections SET status = 'active' WHERE id = \(bind: predecessor)").run()
                let rows = try await sql.raw("SELECT id, status FROM provider_connections").all()
                let statuses = try Dictionary(uniqueKeysWithValues: rows.map {
                    (try $0.decode(column: "id", as: UUID.self), try $0.decode(column: "status", as: String.self))
                })
                #expect(statuses == [destination.id: "disconnected", predecessor: "active"])
            }
        }
    }

    @Test
    func outOfDemandRowsStayExcludedAndAreNotOmissions() async throws {
        try await TestApp.withApp { app, _ in
            let authorization = ProviderFixture.Authorization()
            let prepared = try await ProviderIngestionFixture.prepare(on: app, authorization: authorization)
            let upstream = ProviderIngestionFixture.Upstream(measuredAt: Date().addingTimeInterval(-86_400))
            let worker = try ProviderIngestionFixture.worker(
                on: app, prepared: prepared, authorization: authorization, upstream: upstream, validator: ClinicalEventBatchTests.validator()
            )
            #expect(try await worker.run(connectionID: prepared.connection.id))
            let sql = try ProviderSQL.sql(app.db)
            let checkpointQuery: SQLQueryString = "SELECT status, excluded_rows FROM provider_checkpoints WHERE purpose = 'changes'"
            let checkpoint = try #require(try await sql.raw(checkpointQuery).first())
            #expect(try checkpoint.decode(column: "status", as: String.self) == "ready")
            #expect(try checkpoint.decode(column: "excluded_rows", as: Int.self) == 1)
            #expect(try await sql.raw("SELECT id FROM collection_omissions").all().isEmpty)
        }
    }
}


extension ProviderOmissionTests {
    private struct ClosingClient: ProviderAcquisitionClient {
        let base: any ProviderAcquisitionClient
        let studyID: UUID
        let database: any Database

        var provider: ConnectedProvider { base.provider }
        var qualifiedSourceTokens: Set<String> { base.qualifiedSourceTokens }

        func fetch(_ request: ProviderAcquisitionRequest, credentials: ProviderCredentials) async throws -> ProviderAcquisitionPage {
            let page = try await base.fetch(request, credentials: credentials)
            try #require(page.omissions.count == 1)
            let omission = try #require(page.omissions.first)
            try #require(request.demands.count == 2)
            try #require(request.demands.filter { $0.covers(omission.effectiveAt) }.count == 1)
            try await StudyLifecycleFixture.closeDataCollection(studyID, on: database)
            return page
        }
    }

    private static func omittingConverter(keepsRecord: Bool) -> WithingsMeasurementClient.Converter {
        { group, context in
            try ProviderFHIRConverter.convert(group, context: context).map(WithingsConversion.init).map {
                WithingsConversion(
                    sourceToken: $0.sourceToken,
                    record: keepsRecord ? $0.record : nil,
                    omissions: [.init(code: "provider-omission.not-yet-implemented", location: "measure.value")]
                )
            }
        }
    }

    private static func expectUnacknowledgedPage(on sql: any SQLDatabase) async throws {
        let query = sql.raw("SELECT status, page_sequence, cursor, next_cursor, accepted_through FROM provider_checkpoints WHERE purpose = 'changes'")
        let checkpoint = try #require(try await query.first())
        #expect(try checkpoint.decode(column: "status", as: String.self) == "fetching")
        #expect(try checkpoint.decode(column: "page_sequence", as: Int64.self) == 1)
        #expect(try checkpoint.decode(column: "cursor", as: String?.self) == nil)
        #expect(try checkpoint.decode(column: "next_cursor", as: String?.self) == nil)
        #expect(try checkpoint.decode(column: "accepted_through", as: Date?.self) == nil)
        #expect(try await sql.raw("SELECT id FROM provider_staged_records").all().isEmpty)
        #expect(try await sql.raw("SELECT id FROM collection_omissions").all().isEmpty)
        #expect(try await sql.raw("SELECT omission_id FROM collection_omission_targets").all().isEmpty)
    }

    private static func isGuardViolation(_ error: any Error) -> Bool {
        (error as? PSQLError)?.serverInfo?[.sqlState] == "23514" || (error as? SQLiteError)?.reason == .constraintTriggerFailed
    }

    private static func copyConnection(
        _ originalID: UUID, as id: UUID, sourceID: UUID, on sql: any SQLDatabase, status: String = "disconnected", replace: Bool = false
    ) async throws {
        let insert: SQLQueryString = replace ? "INSERT OR REPLACE" : "INSERT"
        try await sql.raw("""
            \(insert) INTO provider_connections (id, participant_id, registration_id, source_id, account_pseudonym, generation,
                credential_version, account_envelope, status, refresh_state, created_at, renew_after)
            SELECT \(bind: id), participant_id, registration_id, \(bind: sourceID), account_pseudonym, generation,
                credential_version, account_envelope, \(bind: status), refresh_state, created_at, renew_after
            FROM provider_connections WHERE id = \(bind: originalID)
            """)
            .run()
    }
}
