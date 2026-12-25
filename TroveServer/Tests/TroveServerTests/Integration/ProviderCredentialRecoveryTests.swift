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


struct ProviderCredentialRecoveryTests {
    private static func expectDurableOutcome(_ current: ProviderConnection, sourceID: UUID, fails: Bool) {
        #expect(current.sourceID == sourceID)
        #expect(current.credentialVersion == (fails ? 1 : 2))
        #expect((current.credentialEnvelope == nil) == fails)
        #expect(current.refreshState == (fails ? .uncertain : .ready))
        #expect(current.status == (fails ? .reauthorizationRequired : .active))
    }

    @Test(arguments: [false, true])
    func aRefreshIsDurableAndARefusalEndsTheLink(fails: Bool) async throws {
        try await TestApp.withApp { app, _ in
            let authorization = ProviderFixture.Authorization()
            await authorization.setCredentialLifetime(60)
            let prepared = try await ProviderIngestionFixture.prepare(on: app, authorization: authorization)
            await authorization.setCredentialLifetime(600)
            if fails { await authorization.setRefreshFailure(ProviderFailure.reauthorizationRequired) }
            let worker = try ProviderIngestionFixture.worker(
                on: app,
                prepared: prepared,
                authorization: authorization,
                upstream: .init(measuredAt: Date()),
                validator: ClinicalEventBatchTests.validator()
            )
            let dispatch = try #require(try await worker.prepare(connectionID: prepared.connection.id, now: Date()))
            let service = worker.credentialService
            let refreshes = fails ? 2 : 1
            if fails {
                await #expect(throws: ProviderFailure.reauthorizationRequired) { try await service.credentials(for: dispatch.authority) }
                #expect(try await ProviderSQL.connection(prepared.connection.id, on: app.db).status == .active)
                try await ProviderFixture.refreshAnotherLink(on: app.db)
                await #expect(throws: ProviderFailure.reauthorizationRequired) { try await service.credentials(for: dispatch.authority) }
            } else {
                _ = try await service.credentials(for: dispatch.authority)
            }
            #expect(await authorization.refreshes == refreshes)
            try await TestDatabase.withRestartedApplication(app) { reopened in
                let service = ProviderCredentialService(database: reopened.db, vault: prepared.vault, authorization: authorization)
                let current = try await ProviderSQL.connection(prepared.connection.id, on: reopened.db)
                Self.expectDurableOutcome(current, sourceID: prepared.connection.sourceID, fails: fails)
                if fails {
                    await #expect(throws: (any Error).self) { try await service.credentials(for: dispatch.authority) }
                } else {
                    _ = try await service.credentials(for: dispatch.authority)
                }
                #expect(await authorization.refreshes == refreshes)
            }
        }
    }

    /// Nothing but a refusal ends the link. The same token is sent again, and the new one is stored before it is returned.
    @Test(arguments: [ProviderFailure.transient, .invalidPayload, .unavailable])
    func aLostAnswerIsRepeatedWithTheStoredToken(failure: ProviderFailure) async throws {
        try await TestApp.withApp { app, _ in
            let authorization = ProviderFixture.Authorization()
            await authorization.setCredentialLifetime(60)
            let prepared = try await ProviderIngestionFixture.prepare(on: app, authorization: authorization)
            let worker = try ProviderIngestionFixture.worker(
                on: app,
                prepared: prepared,
                authorization: authorization,
                upstream: .init(measuredAt: Date()),
                validator: ClinicalEventBatchTests.validator()
            )
            let dispatch = try #require(try await worker.prepare(connectionID: prepared.connection.id, now: Date()))
            await authorization.setRefreshFailure(failure)
            for _ in 0..<2 {
                await #expect(throws: failure) { try await worker.credentialService.credentials(for: dispatch.authority) }
                let kept = try await ProviderSQL.connection(prepared.connection.id, on: app.db)
                #expect(kept.status == .active && kept.refreshState == .ready && kept.credentialVersion == 1)
                #expect(kept.credentialEnvelope != nil)
                #expect((kept.refreshRefusedSince == nil) == (failure == .transient))
            }
            await authorization.setRefreshFailure(nil)
            await authorization.setCredentialLifetime(600)
            _ = try await worker.credentialService.credentials(for: dispatch.authority)
            let renewed = try await ProviderSQL.connection(prepared.connection.id, on: app.db)
            #expect(renewed.credentialVersion == 2 && renewed.refreshRefusedSince == nil)
            #expect(await authorization.refreshes == 3)
        }
    }

    /// Withings does not document how it refuses a refresh token, so an answer that stays unknown ends the link, but not at once.
    @Test
    func anUnknownRefusalEndsTheLinkAfterThreeDays() async throws {
        try await TestApp.withApp { app, _ in
            let authorization = ProviderFixture.Authorization()
            await authorization.setCredentialLifetime(60)
            let prepared = try await ProviderIngestionFixture.prepare(on: app, authorization: authorization)
            let worker = try ProviderIngestionFixture.worker(
                on: app,
                prepared: prepared,
                authorization: authorization,
                upstream: .init(measuredAt: Date()),
                validator: ClinicalEventBatchTests.validator()
            )
            let service = worker.credentialService
            let dispatch = try #require(try await worker.prepare(connectionID: prepared.connection.id, now: Date()))
            let limit = ProviderCredentialService.maximumRefusalDuration
            let sql = try ProviderSQL.sql(app.db)
            await authorization.setRefreshFailure(ProviderFailure.invalidPayload)
            await #expect(throws: ProviderFailure.invalidPayload) { try await service.credentials(for: dispatch.authority) }
            try await ProviderFixture.refreshAnotherLink(on: app.db)

            try await sql.raw("UPDATE provider_connections SET refresh_refused_since = \(bind: Date().addingTimeInterval(60 - limit))").run()
            await #expect(throws: ProviderFailure.invalidPayload) { try await service.credentials(for: dispatch.authority) }
            #expect(try await ProviderSQL.connection(prepared.connection.id, on: app.db).status == .active)

            // A lost answer says nothing about the token, however long the refusals last.
            try await sql.raw("UPDATE provider_connections SET refresh_refused_since = \(bind: Date().addingTimeInterval(-limit))").run()
            await authorization.setRefreshFailure(ProviderFailure.transient)
            await #expect(throws: ProviderFailure.transient) { try await service.credentials(for: dispatch.authority) }
            #expect(try await ProviderSQL.connection(prepared.connection.id, on: app.db).status == .active)

            await authorization.setRefreshFailure(ProviderFailure.invalidPayload)
            await #expect(throws: ProviderFailure.reauthorizationRequired) { try await service.credentials(for: dispatch.authority) }
            let ended = try await ProviderSQL.connection(prepared.connection.id, on: app.db)
            #expect(ended.status == .reauthorizationRequired && ended.credentialEnvelope == nil)
        }
    }

    /// The new token is stored although the consent ended while the provider answered, and no data is requested with it.
    @Test
    func aWithdrawalDuringARefreshKeepsTheLink() async throws {
        try await TestApp.withApp { app, _ in
            let authorization = ProviderFixture.Authorization()
            await authorization.setCredentialLifetime(60)
            let prepared = try await ProviderIngestionFixture.prepare(on: app, authorization: authorization)
            let worker = try ProviderIngestionFixture.worker(
                on: app,
                prepared: prepared,
                authorization: authorization,
                upstream: .init(measuredAt: Date()),
                validator: ClinicalEventBatchTests.validator()
            )
            let dispatch = try #require(try await worker.prepare(connectionID: prepared.connection.id, now: Date()))
            await authorization.setCredentialLifetime(600)
            let enrollments = prepared.enrollmentIDs
            await authorization.setDuringRefresh {
                try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                    for id in enrollments { _ = try await app.grove[ParticipantEnrollmentService.self].withdraw(enrollmentId: id) }
                }
            }
            await #expect(throws: ProviderFailure.scopeLost) { try await worker.credentialService.credentials(for: dispatch.authority) }
            let kept = try await ProviderSQL.connection(prepared.connection.id, on: app.db)
            #expect(kept.status == .active && kept.refreshState == .ready && kept.credentialVersion == 2)
            #expect(kept.credentialEnvelope != nil)
        }
    }

    /// A second worker waits while a refresh can still run. After that the refresh of a stopped process is repeated.
    @Test
    func aRefreshRunsOnceAtATimeAndIsRepeatedAfterProcessLoss() async throws {
        try await TestApp.withApp { app, _ in
            let authorization = ProviderFixture.Authorization()
            await authorization.setCredentialLifetime(60)
            let prepared = try await ProviderIngestionFixture.prepare(on: app, authorization: authorization)
            let worker = try ProviderIngestionFixture.worker(
                on: app,
                prepared: prepared,
                authorization: authorization,
                upstream: .init(measuredAt: Date()),
                validator: ClinicalEventBatchTests.validator()
            )
            let dispatch = try #require(try await worker.prepare(connectionID: prepared.connection.id, now: Date()))
            // The process can stop after persisting this fence and before learning whether the provider rotated its token.
            try await ProviderSQL.sql(app.db)
                .raw("""
                    UPDATE provider_connections SET refresh_state = 'dispatched', refresh_id = \(bind: UUID()), refresh_started_at = \(bind: Date())
                    WHERE id = \(bind: prepared.connection.id)
                    """)
                .run()
            try await TestDatabase.withRestartedApplication(app) { reopened in
                let service = ProviderCredentialService(database: reopened.db, vault: prepared.vault, authorization: authorization)
                await #expect(throws: ProviderFailure.transient) { try await service.credentials(for: dispatch.authority) }
                let running = try await ProviderSQL.connection(prepared.connection.id, on: reopened.db)
                #expect(running.refreshState == .dispatched && running.credentialVersion == 1)
                #expect(await authorization.refreshes == 0)

                let stopped = Date().addingTimeInterval(-ProviderCredentialService.maximumRefreshDuration - 1)
                try await ProviderSQL.sql(reopened.db).raw("UPDATE provider_connections SET refresh_started_at = \(bind: stopped)").run()
                _ = try await service.credentials(for: dispatch.authority)
                let current = try await ProviderSQL.connection(prepared.connection.id, on: reopened.db)
                #expect(current.refreshState == .ready && current.credentialVersion == 2)
                #expect(await authorization.refreshes == 1)
            }
        }
    }

    /// The token of a link that no study uses is renewed without a data request. A lost answer is repeated within the eight
    /// hours in which Withings accepts the previous token.
    @Test
    func anIdleLinkIsRenewedWithoutReadingData() async throws {
        try await TestApp.withApp { app, _ in
            let scenario = try await WithingsAccountFixture.prepare(on: app)
            for study in 0...1 { try await scenario.withdraw(study, on: app) }
            let id = scenario.prepared.connection.id
            let sql = try ProviderSQL.sql(app.db)
            let store = ProviderWorkerStore(
                database: app.db, registrationIDs: [scenario.prepared.connection.registrationID], minimumDispatchInterval: 1
            )
            let service = ProviderWorkerService(store: store, workers: [.withings: scenario.worker])
            let linked = Date()
            #expect(try await store.dueRenewal(provider: .withings, now: linked.addingTimeInterval(74 * 86_400)) == nil)
            let due = linked.addingTimeInterval(106 * 86_400)
            #expect(try await store.dueRenewal(provider: .withings, now: due) == id)

            await scenario.authorization.setRefreshFailure(ProviderFailure.transient)
            #expect(try await service.tick(now: due))
            #expect(try await !service.tick(now: due.addingTimeInterval(1800)))
            #expect(try await ProviderSQL.connection(id, on: app.db).status == .active)
            await scenario.authorization.setRefreshFailure(nil)
            #expect(try await service.tick(now: due.addingTimeInterval(3600)))
            let renewed = try await ProviderSQL.connection(id, on: app.db)
            #expect(renewed.credentialVersion == 2 && renewed.refreshState == .ready)
            #expect(await scenario.authorization.refreshes == 2)
            #expect(await scenario.account.queries.isEmpty)

            try await sql.raw("UPDATE provider_connections SET renew_after = \(bind: linked)").run()
            await scenario.authorization.setRefreshFailure(ProviderFailure.reauthorizationRequired)
            #expect(try await service.tick(now: due.addingTimeInterval(200_000)))
            #expect(try await scenario.status(on: app).state == .active)
            try await ProviderFixture.refreshAnotherLink(on: app.db)
            #expect(try await service.tick(now: due.addingTimeInterval(203_600)))
            #expect(try await scenario.status(on: app).state == .reauthorizationRequired)
            #expect(try await store.dueRenewal(provider: .withings, now: due.addingTimeInterval(400 * 86_400)) == nil)
        }
    }
}
