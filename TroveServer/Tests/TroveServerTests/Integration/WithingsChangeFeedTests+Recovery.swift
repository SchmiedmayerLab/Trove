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
import TroveAPITypes
@testable import TroveServer
import Vapor


extension WithingsChangeFeedTests {
    /// Runs an action once a number of validations passed, for example between staging and acceptance.
    actor Interruptor {
        private var remaining: Int
        private let action: @Sendable () async throws -> Void

        init(after validations: Int, action: @escaping @Sendable () async throws -> Void) {
            remaining = validations
            self.action = action
        }

        func check() async throws {
            guard remaining > 0 else {
                try await action()
                return
            }
            remaining -= 1
        }
    }

    /// Three changed groups on pages of one, of which the first page is accepted at 1000.
    private static func firstPageAccepted(
        on app: Application, registrationTokens: Set<String> = []
    ) async throws -> WithingsAccountFixture {
        let scenario = try await WithingsAccountFixture.prepare(on: app, pageSize: 1, registrationTokens: registrationTokens)
        try await scenario.run(at: 0)
        try await scenario.run(at: 1)
        for id in 1...3 { await scenario.account.store(Int64(id), measured: scenario.time(-60), at: scenario.time(100)) }
        try await scenario.run(at: 1000)
        return scenario
    }

    private static func offsets(_ scenario: WithingsAccountFixture, last count: Int) async -> [String?] {
        await scenario.account.queries.suffix(count).map { $0["offset"] }
    }

    /// The step fails before it holds a lease, so nothing but the age of the previous page shows that the offset is stale.
    @Test
    func aContinuationThatFailedBeforeItsRequestBeginsAgain() async throws {
        try await TestApp.withApp { app, _ in
            let scenario = try await Self.firstPageAccepted(on: app)
            let connection = scenario.prepared.connection
            let sql = try ProviderSQL.sql(app.db)
            let feed = try #require(try await ProviderCheckpointStore(connectionID: connection.id, sql: sql).feed())
            let work = ProviderWorkerStore.Work(purpose: .changes, connectionID: connection.id, checkpointID: feed.id)
            try await sql.raw("UPDATE provider_registrations SET approved = \(bind: false)").run()
            for offset in [1001.0, 1100, 1300] {
                await #expect(throws: (any Error).self) { try await scenario.worker.perform(work, now: scenario.time(offset)) }
            }
            try await sql.raw("UPDATE provider_registrations SET approved = \(bind: true)").run()
            for offset in [2000.0, 2001, 2002] { try await scenario.run(at: offset) }
            #expect(await Self.offsets(scenario, last: 4) == [nil, nil, "1", "2"])
            #expect(try await Self.grants(scenario, on: app) == 3)
            #expect(try await scenario.status(on: app).acceptedThrough == scenario.time(2000))
        }
    }

    /// A usable offset is served first. Once it expired, the pass starts again and waits behind feeds that are due longer.
    @Test
    func onlyAPassThatCanContinueGoesBeforeOtherFeeds() async throws {
        try await TestApp.withApp { app, _ in
            let scenario = try await Self.firstPageAccepted(on: app)
            let other = try await ProviderRetainedFixture.newConnection(on: app, authorization: scenario.authorization)
            try await ProviderSQL.sql(app.db)
                .raw("UPDATE provider_connections SET created_at = \(bind: scenario.time(-3600)) WHERE id = \(bind: other.id)")
                .run()
            let connection = scenario.prepared.connection
            let store = ProviderWorkerStore(
                database: app.db, registrationIDs: [connection.registrationID, other.registrationID], minimumDispatchInterval: 1
            )
            let continuing = try await store.due(.changes, provider: .withings, now: scenario.time(1001))
            #expect(continuing.map(\.connectionID) == [connection.id, other.id])
            let expired = try await store.due(.changes, provider: .withings, now: scenario.time(1601))
            #expect(expired.map(\.connectionID) == [other.id, connection.id])
        }
    }

    /// The second page waits in storage for two hours. Its offset for the third page is then no longer usable.
    @Test
    func aPageThatWasAcceptedLateBeginsThePassAgain() async throws {
        try await TestApp.withApp { app, _ in
            let scenario = try await Self.firstPageAccepted(on: app)
            let outage = Interruptor(after: 1) { throw FHIRValidationClient.unavailable }
            let interrupted = try scenario.reopened(on: app, validator: ClinicalEventBatchTests.validator { try await outage.check() })
            await #expect(throws: (any Error).self) { try await interrupted.collect(at: 1001) }
            #expect(try await scenario.status(on: app).attempt?.outcome == .transientFailure)
            // The stored page finishes without a request, and the pass then starts at its first page.
            try await scenario.run(at: 8200)
            #expect(try await Self.grants(scenario, on: app) == 2)
            for offset in [8201.0, 8202, 8203] { try await scenario.run(at: offset) }
            #expect(await Self.offsets(scenario, last: 5) == [nil, "1", nil, "1", "2"])
            #expect(try await Self.grants(scenario, on: app) == 3)
        }
    }

    /// Between two pages every carried window loses its consent, and a study with another measure joins.
    @Test
    func aPassWhoseWindowsAreGoneBeginsAgainForTheStudyThatJoined() async throws {
        try await TestApp.withApp { app, _ in
            let scenario = try await Self.firstPageAccepted(on: app, registrationTokens: ["getmeas:9+10"])
            await scenario.account.store(4, measured: scenario.time(-60), measures: [9: 800, 10: 1200], at: scenario.time(200))
            for study in 0...1 { try await scenario.withdraw(study, on: app) }
            let joined = try await ProviderRetainedFixture.addStudy(
                on: app,
                prepared: scenario.prepared,
                registrationID: scenario.prepared.connection.registrationID,
                start: scenario.time(-3600),
                profile: .bloodPressure,
                token: "getmeas:9+10"
            )
            for offset in [1001.0, 1002, 1003, 1004] { try await scenario.run(at: offset) }
            #expect(await Self.offsets(scenario, last: 4) == [nil, "1", "2", "3"])
            #expect(await scenario.account.queries.last?["meastypes"] == "9,10")
            #expect(try await ClinicalEventStore(database: app.db).effectiveGrantCount(studyID: joined.studyID) == 1)
            #expect(try await scenario.status(on: app).acceptedThrough == scenario.time(1001))
        }
    }

    /// The first worker loses its lease while it accepts a page. The second one finishes the page, and nothing is written twice.
    @Test
    func aSecondWorkerFinishesThePageOfAnExpiredLease() async throws {
        try await TestApp.withApp { app, _ in
            let scenario = try await Self.start(on: app)
            for id in 1...2 { await scenario.account.store(Int64(id), measured: scenario.time(-60), at: scenario.time(100)) }
            let takeover = Interruptor(after: 2) {
                try await scenario.expireLease(at: 1300, on: app)
                try await scenario.run(at: 1400)
            }
            let first = try scenario.reopened(on: app, validator: ClinicalEventBatchTests.validator { try await takeover.check() })
            await #expect(throws: ProviderFailure.fenced) { try await first.collect(at: 1000) }
            #expect(try await ProviderRetainedFixture.count("clinical_events", on: app) == 2)
            #expect(try await Self.grants(scenario, on: app) == 2)
            let status = try await scenario.status(on: app)
            #expect(status.attempt?.outcome == .accepted && status.acceptedThrough == scenario.time(1000))
        }
    }

    /// Starts follow the account's clock, and the reported progress never passes either clock.
    @Test(arguments: [-7200.0, 7200])
    func anAccountClockThatDiffersLosesNothing(skew: TimeInterval) async throws {
        try await TestApp.withApp { app, _ in
            let scenario = try await WithingsAccountFixture.prepare(on: app)
            await scenario.account.setSkew(skew)
            try await scenario.run(at: 0)
            try await scenario.run(at: 1)
            for (id, stored) in [(Int64(1), 1000.0), (2, 90_000), (3, 180_000)] {
                await scenario.account.store(id, measured: scenario.time(stored - 60), at: scenario.time(stored + skew))
                try await scenario.run(at: stored + 900)
                #expect(try await Self.grants(scenario, on: app) == Int(id))
                #expect(try await scenario.status(on: app).acceptedThrough == scenario.time(stored + 900 + min(skew, 0)))
            }
        }
    }

    /// Nothing is requested without a consent. A new one gets its own history, which covers the time in between.
    @Test
    func aConsentAfterAWithdrawalStartsAgain() async throws {
        try await TestApp.withApp { app, _ in
            let scenario = try await Self.start(on: app)
            await scenario.account.store(1, measured: scenario.time(-60), at: scenario.time(100))
            try await scenario.run(at: 1000)
            for study in 0...1 { try await scenario.withdraw(study, on: app) }
            let requests = await scenario.account.queries.count
            #expect(try await !scenario.collect(at: 2000))
            await scenario.account.store(2, measured: scenario.time(2500), at: scenario.time(2600))
            #expect(try await !scenario.collect(at: 200_000))
            #expect(await scenario.account.queries.count == requests)

            let joined = try await ProviderRetainedFixture.addStudy(
                on: app,
                prepared: scenario.prepared,
                registrationID: scenario.prepared.connection.registrationID,
                start: scenario.time(-3600)
            )
            // The retained record is granted first, then current data starts, then history finds what was stored in between.
            for offset in [300_000.0, 300_001, 300_002] { try await scenario.run(at: offset) }
            #expect(try await ClinicalEventStore(database: app.db).effectiveGrantCount(studyID: joined.studyID) == 2)
            let status = try await scenario.status(on: app)
            #expect(status.history == .complete && status.acceptedThrough == scenario.time(300_001))
        }
    }

    /// The feed keeps its start while the account is disconnected, and continues from it.
    @Test
    func aReconnectedAccountContinuesFromItsLastStart() async throws {
        try await TestApp.withApp { app, _ in
            let scenario = try await Self.start(on: app)
            #expect(try await scenario.disconnect(on: app).state == .disconnected)
            await scenario.account.store(1, measured: scenario.time(1500), at: scenario.time(1510))
            #expect(try await !scenario.collect(at: 2000))
            let connection = try await scenario.reconnect(on: app)
            #expect(connection.id == scenario.prepared.connection.id && connection.state == .active)
            // The account is linked again in the present, which is 40 days after the scenario began.
            try await scenario.run(at: 41 * 86_400)
            #expect(try await Self.grants(scenario, on: app) == 1)
            let starts = await scenario.account.queries.compactMap { $0["lastupdate"] }
            #expect(starts.count == 2 && Set(starts).count == 1)
        }
    }

    @Test
    func aRefusedDataRequestIsRepeatedWithANewToken() async throws {
        try await TestApp.withApp { app, _ in
            let scenario = try await Self.start(on: app)
            await scenario.account.store(1, measured: scenario.time(500), at: scenario.time(510))
            await scenario.account.fail(401)
            await #expect(throws: ProviderFailure.reauthorizationRequired) { try await scenario.collect(at: 1000) }
            #expect(await scenario.authorization.refreshes == 0)
            try await scenario.run(at: 1100)
            #expect(await scenario.authorization.refreshes == 1)
            #expect(try await Self.grants(scenario, on: app) == 1)
            let status = try await scenario.status(on: app)
            #expect(status.state == .active && !status.requiresReauthorization)
        }
    }

    /// Refreshes that succeed do not hide that every data request is refused.
    @Test
    func refusedDataRequestsOfferANewAuthorizationAfterThreeDays() async throws {
        try await TestApp.withApp { app, _ in
            let scenario = try await Self.start(on: app)
            await scenario.account.fail(401, times: 3)
            for offset in [1000.0, 1100] {
                await #expect(throws: ProviderFailure.reauthorizationRequired) { try await scenario.collect(at: offset) }
            }
            #expect(await scenario.authorization.refreshes == 1)
            #expect(try await !scenario.status(on: app).requiresReauthorization)

            let past = Date().addingTimeInterval(-ProviderCredentialService.maximumRefusalDuration)
            try await ProviderSQL.sql(app.db)
                .raw("UPDATE provider_connections SET data_refused_since = \(bind: past) WHERE data_refused_since IS NOT NULL")
                .run()
            await #expect(throws: ProviderFailure.reauthorizationRequired) { try await scenario.collect(at: 1300) }
            #expect(await scenario.authorization.refreshes == 2)
            let refused = try await scenario.status(on: app)
            #expect(refused.state == .active && refused.requiresReauthorization)

            try await scenario.run(at: 1600)
            let accepted = try await scenario.status(on: app)
            #expect(accepted.state == .active && !accepted.requiresReauthorization)
        }
    }
}
