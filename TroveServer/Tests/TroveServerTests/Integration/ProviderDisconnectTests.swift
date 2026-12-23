// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import FluentPostgresDriver
import Foundation
import SQLKit
import Testing
@testable import TroveServer
import Vapor
import VaporTesting


struct ProviderDisconnectTests {
    private struct InterceptedExchange: ProviderAuthorizationClient {
        let base: any ProviderAuthorizationClient
        let beforeReturn: @Sendable () async throws -> Void

        func exchange(registration: ProviderRegistration, code: String, redirect: URL, verifier: String?) async throws -> ProviderCredentials {
            let credentials = try await base.exchange(registration: registration, code: code, redirect: redirect, verifier: verifier)
            try await beforeReturn()
            return credentials
        }

        func refresh(registration: ProviderRegistration, credentials: ProviderCredentials) async throws -> ProviderCredentials {
            throw ProviderFailure.unavailable
        }
    }

    private static func withService(
        _ body: @escaping @Sendable (Application, ProviderConnectionService) async throws -> Void
    ) async throws {
        try await TestApp.withApp { app, _ in
            try await ParticipantFixtures.createParticipant(on: app.db)
            let service = try ProviderFixture.service(on: app, authorization: .init())
            try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) { try await body(app, service) }
        }
    }

    private static func link(_ service: ProviderConnectionService) async throws -> (ProviderConnectionService.Status, registration: UUID) {
        let registration = try ProviderFixture.registration()
        try await ProviderRegistrationStore(database: service.database).configure(
            registration, approved: true, audit: ClinicalEventStoreTests.researcher.auditContext
        )
        let intent = try await service.start(registrationID: registration.id, redirectID: "native")
        return (try await service.complete(id: intent.id, state: ProviderFixture.state(intent), code: UUID().uuidString), registration.id)
    }

    private static func intents(_ id: UUID, on database: any Database) async throws -> Int {
        let sql = try ProviderSQL.sql(database)
        return try await sql.raw("""
            SELECT id FROM provider_link_intents WHERE id = \(bind: id) AND status = 'uncertain' AND verifier_envelope = ''
                AND connection_id IS NULL
            """)
            .all().count
    }

    @Test
    func disconnectEndsPendingLinksOfItsRegistrationOnly() async throws {
        try await Self.withService { app, service in
            let (original, registration) = try await Self.link(service)
            let (sibling, siblingRegistration) = try await Self.link(service)
            let old = try await service.start(registrationID: registration, redirectID: "native")
            let other = try await service.start(registrationID: siblingRegistration, redirectID: "native")
            let disconnected = try await service.disconnect(id: original.id)
            #expect(disconnected.state == .disconnected && disconnected.generation == original.generation + 1)
            #expect(try await service.disconnect(id: original.id).generation == disconnected.generation)
            await #expect(throws: ProviderFailure.reauthorizationRequired) {
                try await service.complete(id: old.id, state: ProviderFixture.state(old), code: UUID().uuidString)
            }
            #expect(try await Self.intents(old.id, on: app.db) == 1)
            let unaffected = try await service.complete(id: other.id, state: ProviderFixture.state(other), code: UUID().uuidString)
            #expect(unaffected.id == sibling.id && unaffected.state == .active)
            let sql = try ProviderSQL.sql(app.db)
            let events = try await sql.raw("""
                SELECT target_id, target_version FROM audit_events WHERE action = 'provider.connection.disconnected'
                """)
                .all()
            #expect(events.count == 1)
            #expect(try events.first?.decode(column: "target_id", as: UUID.self) == original.id)
            #expect(try events.first?.decode(column: "target_version", as: String.self) == String(disconnected.generation))
        }
    }

    @Test
    func exchangeInFlightCannotReconnect() async throws {
        try await Self.withService { app, service in
            let (original, registration) = try await Self.link(service)
            let intent = try await service.start(registrationID: registration, redirectID: "native")
            let competing = try ProviderConnectionService(
                database: app.db,
                vault: service.vault,
                sourceKeyring: service.sourceKeyring,
                authorization: InterceptedExchange(base: service.authorization) { _ = try await service.disconnect(id: original.id) }
            )
            await #expect(throws: ProviderFailure.fenced) {
                try await competing.complete(id: intent.id, state: ProviderFixture.state(intent), code: UUID().uuidString)
            }
            #expect(try await Self.intents(intent.id, on: app.db) == 1)
            let after = try await ProviderSQL.connection(original.id, on: app.db)
            #expect(after.status == .disconnected && after.generation == original.generation + 1)
        }
    }

    @Test
    func disconnectCancelsAnAcquisitionInProgress() async throws {
        try await TestApp.withApp { app, _ in
            let authorization = ProviderFixture.Authorization()
            let prepared = try await ProviderIngestionFixture.prepare(on: app, authorization: authorization)
            let worker = try ProviderIngestionFixture.worker(
                on: app,
                prepared: prepared,
                authorization: authorization,
                upstream: .init(measuredAt: Date()),
                validator: ClinicalEventBatchTests.validator()
            )
            let id = prepared.connection.id
            let dispatch = try #require(try await worker.prepare(connectionID: id, sourceToken: "getmeas:1", now: Date()))
            let sql = try ProviderSQL.sql(app.db)
            let query: SQLQueryString = "SELECT * FROM provider_checkpoints WHERE id = \(bind: dispatch.authority.checkpointID)"
            let before = try ProviderCheckpoint(row: #require(try await sql.raw(query).first()))
            #expect(before.status == .fetching && before.leaseID == dispatch.authority.leaseID && before.leaseUntil != nil)
            try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                _ = try await ProviderFixture.service(on: app, authorization: authorization).disconnect(id: id)
            }
            let after = try ProviderCheckpoint(row: #require(try await sql.raw(query).first()))
            #expect(after.status == .blocked && after.leaseID == nil && after.leaseUntil == nil)
            #expect(after.generation == before.generation && after.window == before.window)
        }
    }
}


extension ProviderDisconnectTests {
    /// An acquisition skips enrollments whose accepted scopes never use its route, so it does not wait for them.
    @Test(.enabled(if: Environment.get("TROVE_TEST_POSTGRES_PORT") != nil, "Requires PostgreSQL row locks"))
    func demandDoesNotWaitForUnrelatedEnrollments() async throws {
        try await TestApp.withApp { app, _ in
            let registration = try ProviderFixture.registration()
            let prepared = try await ProviderIngestionFixture.prepare(on: app, authorization: .init(), registration: registration)
            let enrollments = try await Enrollment.query(on: app.db).filter(\.$id ~~ prepared.enrollmentIDs).all()
            let participant = try #require(enrollments.first).$participant.id
            let load: @Sendable (String) async throws -> Int = { token in
                try await app.db.transaction { transaction in
                    try await ProviderSQL.sql(transaction).raw("SET LOCAL lock_timeout = '200ms'").run()
                    let approved = try await ProviderRegistrationStore.requireApproved(registration.id, on: transaction, lock: true)
                    return try await ProviderDemandStore.load(
                        participantID: participant,
                        registration: approved.configuration,
                        sourceToken: token,
                        asOf: Date(),
                        purpose: .acquisition,
                        on: transaction
                    )
                    .count
                }
            }
            #expect(try await load("getmeas:1") == 2)
            try await app.db.transaction { holder in
                _ = try await ConsentRepository(database: holder).lockEnrollment(id: prepared.enrollmentIDs[0], on: holder)
                #expect(try await load("getmeas:11") == 0)
                await #expect { try await load("getmeas:1") } throws: { ($0 as? PSQLError)?.serverInfo?[.sqlState] == "55P03" }
            }
        }
    }
}
