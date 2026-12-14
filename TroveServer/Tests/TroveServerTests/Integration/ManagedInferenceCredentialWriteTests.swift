// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Crypto
import Fluent
import Foundation
import SQLKit
import Synchronization
import Testing
@testable import TroveServer


struct ManagedInferenceCredentialWriteTests {
    enum Outcome: CaseIterable {
        case confirmed, authorityUnavailable, grantRevoked, startInterrupted, responseLost
        case cancelledBeforeStart, cancelledWhileAwaitingResponse

        var releasesReservation: Bool {
            self == .authorityUnavailable || self == .grantRevoked || self == .cancelledBeforeStart
        }
    }

    private enum Event: Equatable, Sendable {
        case prepared, authorityLoaded, reserveAuthorized, dispatchAuthorized, submitted, response, cancelled
    }

    private enum FixtureError: Error {
        case authorityUnavailable, grantRevoked, startInterrupted, responseLost
    }

    private struct CancellationGate: Sendable {
        private let arrival = AsyncStream<Void>.makeStream()
        private let release = AsyncStream<Void>.makeStream()

        func pause() async {
            arrival.continuation.yield(())
            var iterator = release.stream.makeAsyncIterator()
            _ = await iterator.next()
        }

        func didPause() async -> Bool {
            var iterator = arrival.stream.makeAsyncIterator()
            return await iterator.next() != nil
        }

        func finish() {
            arrival.continuation.finish()
            release.continuation.finish()
        }
    }

    private final class Fixture: Sendable {
        let database: any Database
        let context: ManagedInferenceCredentialStore.Context
        let trace = Mutex<[Event]>([])
        let cancellation = CancellationGate()

        init(database: any Database, context: ManagedInferenceCredentialStore.Context) {
            self.database = database
            self.context = context
        }

        func record(_ event: Event) {
            trace.withLock { $0.append(event) }
        }

        func state(on sql: any SQLDatabase) async throws -> String? {
            let row = try await sql.raw("""
                SELECT state FROM inference_credential_versions WHERE id = \(bind: context.credentialRevision)
                """)
                .first()
            return try row?.decode(column: "state", as: String.self)
        }

        func authorize(_ transaction: any Database, group: UUID, outcome: Outcome) async throws -> AuditEvent.Context {
            #expect(transaction.inTransaction && group == context.groupID)
            let sql = try #require(transaction as? any SQLDatabase)
            let current = try await state(on: sql)
            if current == nil {
                record(.reserveAuthorized)
            } else {
                #expect(current == "dispatching")
                record(.dispatchAuthorized)
                if outcome == .grantRevoked { throw FixtureError.grantRevoked }
                if outcome == .cancelledBeforeStart { await cancellation.pause() }
            }
            return .init(actor: .init(issuer: "https://identity.example", subject: "fixture-operator"))
        }

        func response(for resource: String, outcome: Outcome) async throws -> Data {
            record(.response)
            if outcome == .cancelledWhileAwaitingResponse {
                await cancellation.pause()
                try Task.checkCancellation()
            }
            let sql = try #require(database as? any SQLDatabase)
            // Reacquiring the connection's write lock proves dispatch released it before awaiting the response.
            let row = if sql.dialect.name == "postgresql" {
                try await sql.raw("SELECT id FROM inference_connections WHERE id = \(bind: context.connectionID) FOR UPDATE NOWAIT").first()
            } else {
                try await sql.raw("""
                    UPDATE inference_connections SET disabled_at = disabled_at WHERE id = \(bind: context.connectionID) RETURNING id
                    """)
                    .first()
            }
            try #require(row != nil)
            if outcome == .responseLost { throw FixtureError.responseLost }
            return Data("""
                {"name":"\(resource)/versions/7","state":"ENABLED"}
                """.utf8)
        }
    }

    private static func exercise(_ fixture: Fixture, outcome: Outcome) async throws {
        let sql = try #require(fixture.database as? any SQLDatabase)
        let resource = try ManagedInferenceCredentialStore.Resource(projectNumber: 1, secretID: "write-fixture")
        let key = try CredentialEncryption(currentKeyID: "fixture", keys: ["fixture": SymmetricKey(size: .bits256)])
        let credential = Data("synthetic-fixture".utf8)
        let writes = InferenceCredentialWrites(database: fixture.database)
        let store = ManagedInferenceCredentialStore(resource: resource, encryption: key) { method, url, body in
            #expect(method == .post && body != nil && url.path().hasSuffix(":addVersion"))
            let current = try await fixture.state(on: sql)
            #expect(current != "dispatching")
            fixture.record(.prepared)
            return .write {
                fixture.record(.submitted)
                if outcome == .startInterrupted { throw FixtureError.startInterrupted }
                return .init(response: { try await fixture.response(for: resource.name, outcome: outcome) }, cancel: { fixture.record(.cancelled) })
            }
        }
        let write: @Sendable () async throws -> ManagedInferenceCredentialStore.ConfirmedWrite = {
            try await store.reserveAndAdd(
                credential, context: fixture.context, registeredRouteID: "fixture", writes: writes
            ) {
                fixture.record(.authorityLoaded)
                if outcome == .authorityUnavailable, try await fixture.state(on: sql) == "dispatching" {
                    throw FixtureError.authorityUnavailable
                }
                return { transaction, group in
                    try await fixture.authorize(transaction, group: group, outcome: outcome)
                }
            }
        }

        try await verifyOutcome(outcome, fixture: fixture, sql: sql, write: write)
        let retry: (ManagedInferenceCredentialStore.Context) async throws -> ManagedInferenceCredentialStore.ConfirmedWrite = { context in
            try await store.reserveAndAdd(credential, context: context, registeredRouteID: "fixture", writes: writes) {
                { _, _ in .init(actor: .init(issuer: "https://identity.example", subject: "fixture-operator")) }
            }
        }
        let beforeRetry = fixture.trace.withLock { $0 }
        await #expect(throws: InferenceCredentialWrites.Failure.unavailable) { try await retry(fixture.context) }
        #expect(fixture.trace.withLock { $0 } == beforeRetry + [.prepared])
        if outcome == .cancelledWhileAwaitingResponse {
            let fresh = ManagedInferenceCredentialStore.Context(
                groupID: fixture.context.groupID, connectionID: fixture.context.connectionID, credentialRevision: UUID()
            )
            await #expect(throws: InferenceCredentialWrites.Failure.unavailable) { try await retry(fresh) }
            #expect(fixture.trace.withLock { $0 } == beforeRetry + [.prepared, .prepared])
        }
    }

    private static func verifyOutcome(
        _ outcome: Outcome,
        fixture: Fixture,
        sql: any SQLDatabase,
        write: @escaping @Sendable () async throws -> ManagedInferenceCredentialStore.ConfirmedWrite
    ) async throws {
        let authorized: [Event] = [.prepared, .authorityLoaded, .reserveAuthorized, .authorityLoaded, .dispatchAuthorized]
        switch outcome {
        case .confirmed:
            #expect(try await write().reference.version == 7)
            #expect(try await fixture.state(on: sql) == "confirmed")
            #expect(fixture.trace.withLock { $0 } == authorized + [.submitted, .response])
        case .authorityUnavailable:
            await #expect(throws: FixtureError.authorityUnavailable) { try await write() }
            #expect(try await fixture.state(on: sql) == "not-sent")
            #expect(fixture.trace.withLock { $0 } == Array(authorized.dropLast()))
        case .grantRevoked:
            await #expect(throws: FixtureError.grantRevoked) { try await write() }
            #expect(try await fixture.state(on: sql) == "not-sent")
            #expect(fixture.trace.withLock { $0 } == authorized)
        case .startInterrupted:
            await #expect(throws: ManagedInferenceCredentialStore.Failure.writeUnconfirmed) { try await write() }
            #expect(try await fixture.state(on: sql) == "uncertain")
            #expect(fixture.trace.withLock { $0 } == authorized + [.submitted])
        case .responseLost:
            await #expect(throws: ManagedInferenceCredentialStore.Failure.writeUnconfirmed) { try await write() }
            #expect(try await fixture.state(on: sql) == "uncertain")
            #expect(fixture.trace.withLock { $0 } == authorized + [.submitted, .response, .cancelled])
        case .cancelledWhileAwaitingResponse:
            let attempt = try await cancelWrite(write, at: fixture.cancellation)
            await #expect(throws: ManagedInferenceCredentialStore.Failure.writeUnconfirmed) { try await attempt.value }
            #expect(try await fixture.state(on: sql) == "uncertain")
            #expect(fixture.trace.withLock { $0 } == authorized + [.submitted, .response, .cancelled])
        case .cancelledBeforeStart:
            let attempt = try await cancelWrite(write, at: fixture.cancellation)
            await #expect(throws: CancellationError.self) { try await attempt.value }
            #expect(try await fixture.state(on: sql) == "not-sent")
            #expect(fixture.trace.withLock { $0 } == authorized)
        }
    }

    private static func cancelWrite(
        _ write: @escaping @Sendable () async throws -> ManagedInferenceCredentialStore.ConfirmedWrite, at gate: CancellationGate
    ) async throws -> Task<ManagedInferenceCredentialStore.ConfirmedWrite, any Error> {
        let attempt = Task {
            defer { gate.finish() }
            return try await write()
        }
        try #require(await gate.didPause())
        attempt.cancel()
        gate.finish()
        return attempt
    }

    @Test(arguments: Outcome.allCases)
    func submitsOnlyWithACommittedReservationAndCurrentGrant(outcome: Outcome) async throws {
        try await TestApp.withApp(token: .none) { app, _ in
            let database = app.db
            let sql = try #require(database as? any SQLDatabase)
            let group = try await GroupFixtures.createGroup(on: database).requireId()
            let connection = UUID()
            try await sql.raw("""
                INSERT INTO inference_connections (id, group_id, label, route_id)
                VALUES (\(bind: connection), \(bind: group), 'Write fixture', 'fixture')
                """)
                .run()
            let context = ManagedInferenceCredentialStore.Context(groupID: group, connectionID: connection, credentialRevision: UUID())
            try await Self.exercise(.init(database: database, context: context), outcome: outcome)
            if outcome.releasesReservation {
                let next = ManagedInferenceCredentialStore.Context(
                    groupID: group, connectionID: connection, credentialRevision: UUID()
                )
                try await Self.exercise(.init(database: database, context: next), outcome: .confirmed)
            }
        }
    }
}


extension ManagedInferenceCredentialWriteTests {
    @Test
    func awsConfirmationRequiresCanonicalRowUUID() async throws {
        try await TestApp.withApp(token: .none) { app, _ in
            let sql = try #require(app.db as? any SQLDatabase)
            let group = try await GroupFixtures.createGroup(on: app.db).requireId()
            let connection = UUID()
            try await sql.raw("""
                INSERT INTO inference_connections (id, group_id, label, route_id)
                VALUES (\(bind: connection), \(bind: group), 'AWS version fixture', 'fixture')
                """)
                .run()
            try await AWSTeamCredentialPersistenceTests.verifyAWSVersionConstraint(connection: connection, on: sql)
        }
    }
}
