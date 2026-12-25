//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Fluent
import Foundation
import SQLKit
import Testing
@testable import TroveServer


struct ProviderWorkerTests {
    @Test
    func replicasShareTheDispatchBudgetAcrossARestart() async throws {
        try await TestApp.withApp { app, _ in
            let store = ProviderWorkerStore(database: app.db, registrationIDs: [], minimumDispatchInterval: 5)
            let now = Date()
            #expect(try await store.claim(.withings, now: now) == 1)
            let replica = ProviderWorkerStore(database: app.db, registrationIDs: [], minimumDispatchInterval: 5)
            #expect(try await replica.claim(.withings, now: now) == nil)
            try await TestDatabase.withRestartedApplication(app) { reopened in
                let restarted = ProviderWorkerStore(database: reopened.db, registrationIDs: [], minimumDispatchInterval: 5)
                #expect(try await restarted.claim(.withings, now: now.addingTimeInterval(4)) == nil)
                #expect(try await restarted.claim(.withings, now: now.addingTimeInterval(5)) == 2)
                try await restarted.hold(.withings, until: now.addingTimeInterval(100), now: now)
                #expect(try await restarted.claim(.withings, now: now.addingTimeInterval(99)) == nil)
                #expect(try await restarted.claim(.withings, now: now.addingTimeInterval(100)) == 3)
            }
        }
    }

    @Test
    func oneTickDoesOnePieceOfWorkAndAnIdleConnectionSpendsNothing() async throws {
        try await TestApp.withApp { app, _ in
            let authorization = ProviderFixture.Authorization()
            let prepared = try await ProviderIngestionFixture.prepare(on: app, authorization: authorization)
            let upstream = ProviderIngestionFixture.Upstream(measuredAt: Date().addingTimeInterval(-30))
            let worker = try ProviderIngestionFixture.worker(
                on: app, prepared: prepared, authorization: authorization, upstream: upstream, validator: ClinicalEventBatchTests.validator()
            )
            let store = ProviderWorkerStore(database: app.db, registrationIDs: [prepared.connection.registrationID], minimumDispatchInterval: 5)
            let service = ProviderWorkerService(store: store, workers: [.withings: worker])
            let now = Date()
            #expect(try await service.tick(now: now))
            #expect(await upstream.requests == 1)
            #expect(try await !service.tick(now: now.addingTimeInterval(1)))
            #expect(try await service.tick(now: now.addingTimeInterval(6)))
            #expect(await upstream.requests == 2)
            #expect(try await !service.tick(now: now.addingTimeInterval(12)))
            #expect(await upstream.requests == 2)
            #expect(try await store.claim(.withings, now: now.addingTimeInterval(12)) == 3)
            let sql = try ProviderSQL.sql(app.db)
            #expect(try await sql.raw("SELECT id FROM clinical_events").all().count == 1)
            #expect(try await sql.raw("SELECT study_id FROM study_data_grants").all().count == 2)
        }
    }

    /// SQLite reads this time back later than it was written. The clock on Linux returns such times.
    /// PostgreSQL never stores a time later than the given one, so the test proves the rule on SQLite only.
    @Test
    func aTimeFinerThanTheDatabaseStoresStartsTheFeedAndItsNextPass() async throws {
        try await TestApp.withApp { app, _ in
            let authorization = ProviderFixture.Authorization()
            let prepared = try await ProviderIngestionFixture.prepare(on: app, authorization: authorization)
            let upstream = ProviderIngestionFixture.Upstream(measuredAt: Date().addingTimeInterval(-30))
            let worker = try ProviderIngestionFixture.worker(
                on: app, prepared: prepared, authorization: authorization, upstream: upstream, validator: ClinicalEventBatchTests.validator()
            )
            let now = Date().flooredToMicrosecond.addingTimeInterval(0.000_000_7)
            #expect(try await worker.run(connectionID: prepared.connection.id, now: now))
            #expect(try await worker.run(connectionID: prepared.connection.id, now: now))
            #expect(await upstream.requests == 2)
        }
    }

    @Test
    func aRetryTimeIsKeptWithTheFeedAndPausesTheProvider() async throws {
        try await TestApp.withApp { app, _ in
            let authorization = ProviderFixture.Authorization()
            let prepared = try await ProviderIngestionFixture.prepare(on: app, authorization: authorization)
            let now = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.up))
            let retry = now.addingTimeInterval(7200)
            let worker = try ProviderIngestionFixture.worker(
                on: app,
                prepared: prepared,
                authorization: authorization,
                transport: .init { _, _, _, _ in throw ProviderTransportRetry(notBefore: retry) },
                validator: ClinicalEventBatchTests.validator()
            )
            let registrationIDs: Set = [prepared.connection.registrationID]
            let store = ProviderWorkerStore(database: app.db, registrationIDs: registrationIDs, minimumDispatchInterval: 5)
            #expect(try await ProviderWorkerService(store: store, workers: [.withings: worker]).tick(now: now))
            try await TestDatabase.withRestartedApplication(app) { reopened in
                let reopenedStore = ProviderWorkerStore(database: reopened.db, registrationIDs: registrationIDs, minimumDispatchInterval: 5)
                #expect(try await reopenedStore.due(.changes, provider: .withings, now: retry.addingTimeInterval(-1)).isEmpty)
                #expect(try await reopenedStore.due(.changes, provider: .withings, now: retry).count == 1)
                #expect(try await reopenedStore.claim(.withings, now: now.addingTimeInterval(3599)) == nil)
                let sql = try ProviderSQL.sql(reopened.db)
                let feed = try #require(try await ProviderCheckpointStore(connectionID: prepared.connection.id, sql: sql).feed())
                #expect(feed.failureKind == .transient && feed.acceptedThrough == nil)
                #expect(try await sql.raw("SELECT id FROM clinical_events").all().isEmpty)
            }
        }
    }
    /// The consent moves ahead of the clock before the pass, or while the pass holds a lease and validates its page.
    @Test(arguments: [false, true])
    func aConsentAheadOfTheClockPostponesTheFeedWithoutAFailure(leased: Bool) async throws {
        try await TestApp.withApp { app, _ in
            let authorization = ProviderFixture.Authorization()
            let prepared = try await ProviderIngestionFixture.prepare(on: app, authorization: authorization)
            let connectionID = prepared.connection.id
            let consents = try await EnrollmentConsent.query(on: app.db).filter(\.$enrollment.$id == prepared.enrollmentIDs[0]).all()
            let consent = try #require(consents.first)
            let consentID = try consent.requireID()
            let accepted = try #require(consent.createdAt)
            let moveAhead: @Sendable () async throws -> Void = {
                try await ClinicalEventBatchTests.setAcceptance(Date().addingTimeInterval(60), consent: consentID, on: app.db)
            }
            let upstream = ProviderIngestionFixture.Upstream(measuredAt: Date().addingTimeInterval(-30))
            func worker(_ validator: FHIRValidationClient) throws -> ProviderIngestionService {
                try ProviderIngestionFixture.worker(
                    on: app, prepared: prepared, authorization: authorization, upstream: upstream, validator: validator
                )
            }
            if !leased { try await moveAhead() }
            let waiting = try worker(leased ? ClinicalEventBatchTests.validator(beforeValidation: moveAhead) : ClinicalEventBatchTests.validator())
            await #expect { try await waiting.run(connectionID: connectionID) } throws: { ServerError.isClockDeferral($0) }
            #expect(await upstream.requests == (leased ? 1 : 0))

            let sql = try ProviderSQL.sql(app.db)
            let feed = try #require(try await ProviderCheckpointStore(connectionID: connectionID, sql: sql).feed())
            #expect(feed.failureCount == 0 && feed.failureKind == nil)
            #expect(feed.leaseID == nil && feed.leaseUntil == nil)
            #expect((1...61).contains(feed.nextAttempt.timeIntervalSinceNow))
            #expect(try await sql.raw("SELECT id FROM clinical_events").all().isEmpty)

            try await ClinicalEventBatchTests.setAcceptance(accepted, consent: consentID, on: app.db)
            // SQLite reads a time rounded to the microsecond, which can be earlier than the stored one.
            let due = feed.nextAttempt.addingTimeInterval(1)
            #expect(try await worker(ClinicalEventBatchTests.validator()).run(connectionID: connectionID, now: due))
            #expect(try await sql.raw("SELECT study_id FROM study_data_grants").all().count == 2)
        }
    }
}
