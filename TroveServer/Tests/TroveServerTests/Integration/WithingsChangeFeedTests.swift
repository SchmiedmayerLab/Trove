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


/// The change feed accepts what Withings stores or changes later, and history covers what it stored before the feed.
struct WithingsChangeFeedTests {
    enum Interruption: CaseIterable, Sendable { case failure, delay, crash }

    private static let day: TimeInterval = 86_400

    /// The pass at 0 starts the feed, and the next request completes the history of the default windows.
    static func start(on app: Application) async throws -> WithingsAccountFixture {
        let scenario = try await WithingsAccountFixture.prepare(on: app)
        try await scenario.run(at: 0)
        try await scenario.run(at: 1)
        #expect(try await !scenario.collect(at: 2))
        return scenario
    }

    static func grants(
        _ scenario: WithingsAccountFixture, on app: Application, study: Int = 0, currentOnly: Bool = true
    ) async throws -> Int {
        try await ClinicalEventStore(database: app.db)
            .effectiveGrantCount(studyID: scenario.prepared.studyIDs[study], currentOnly: currentOnly)
    }

    static func omissionCodes(_ scenario: WithingsAccountFixture, on app: Application) async throws -> [String] {
        try await StudyOmissionQuery(database: app.db)
            .page(studyID: scenario.prepared.studyIDs[0], before: nil, limit: 10).omissions
            .flatMap { $0.record.reasons.map(\.code) }
    }

    private static func starts(_ queries: some Sequence<[String: String]>) -> [Int64] {
        queries.compactMap { $0["lastupdate"].flatMap(Int64.init) }
    }

    private static func export(_ study: UUID, on app: Application, bearer: String?) async throws -> String {
        let created = try await FrozenStudyExportTests.create(study: study, request: UUID(), app: app, bearer: bearer)
        try #require(created.status == .ok)
        let path = "\(apiBasePath)/studies/\(study)/exports/\(try FrozenStudyExportTests.manifest(created).id)"
        let execution = try await app.sendRequest(.POST, path + "/execution?background=false") { $0.bearerAuth(bearer) }
        try #require(execution.status == .ok)
        #expect(try FrozenStudyExportTests.manifest(execution).recordCount == 1)
        let download = try await app.sendRequest(.GET, path + "/download") { $0.bearerAuth(bearer) }
        try #require(download.status == .ok)
        let archive = try TarArchiveFixture.extract(Data(download.body.readableBytesView))
        return archive.entries.map { String(decoding: $0.bytes, as: UTF8.self) }.joined(separator: "\n")
    }

    /// The scale and the cuff upload after the time was covered. A person enters or corrects a value in the app.
    @Test(arguments: [-1800.0, 100.0], [902.0, 90_000.0])
    func aMeasurementStoredAfterItsTimeWasCoveredIsAccepted(measured: TimeInterval, uploaded: TimeInterval) async throws {
        try await TestApp.withApp { app, _ in
            let scenario = try await Self.start(on: app)
            try await scenario.run(at: 901)
            #expect(try await Self.grants(scenario, on: app) == 0)
            await scenario.account.store(1, measured: scenario.time(measured), at: scenario.time(uploaded))
            try await scenario.run(at: uploaded + 900)
            #expect(try await Self.grants(scenario, on: app) == 1)
            #expect(try await Self.grants(scenario, on: app, study: 1) == 1)
            // The next pass returns the group again. Its accepted version is neither staged nor stored a second time.
            try await scenario.run(at: uploaded + 1800)
            #expect(try await ProviderRetainedFixture.count("clinical_events", on: app) == 1)
            #expect(try await ProviderRetainedFixture.count("provider_staged_records", on: app) == 1)
        }
    }

    /// A group can be stored in the second in which a pass is answered, after the answer.
    @Test
    func anUploadDuringAPassArrivesWithTheNextOne() async throws {
        try await TestApp.withApp { app, _ in
            let scenario = try await Self.start(on: app)
            try await scenario.run(at: 2 * Self.day)
            await scenario.account.store(1, measured: scenario.time(990), at: scenario.time(2 * Self.day))
            try await scenario.run(at: 2 * Self.day + 900)
            #expect(try await Self.grants(scenario, on: app) == 1)
            // The first start precedes the feed by the overlap. Later ones follow the server's time of the previous pass.
            let base = Int64(scenario.base.timeIntervalSince1970), day = Int64(Self.day)
            #expect(await Self.starts(scenario.account.queries) == [base - day, base - day, base + day])
        }
    }

    /// The overlap returns the group until its time is reached. When it would not return again, it becomes an omission.
    @Test(arguments: [5000.0, 200_000.0])
    func aMeasurementDatedAheadIsAcceptedLaterOrOmitted(measured: TimeInterval) async throws {
        try await TestApp.withApp { app, _ in
            // Only an omission can name a time that has not come yet, so that case runs in the present.
            let isOmitted = measured > 90_000
            let base = Date().addingTimeInterval(isOmitted ? 0 : -3 * Self.day)
            let scenario = try await WithingsAccountFixture.prepare(on: app, base: base)
            try await scenario.run(at: 0)
            try await scenario.run(at: 1)
            await scenario.account.store(1, measured: scenario.time(measured), at: scenario.time(500))
            try await scenario.run(at: 1000)
            #expect(try await Self.grants(scenario, on: app) == 0)
            #expect(try await Self.omissionCodes(scenario, on: app).isEmpty)
            for offset in [80_000.0, 90_000, 200_100] { try await scenario.run(at: offset) }
            #expect(try await Self.grants(scenario, on: app) == (isOmitted ? 0 : 1))
            #expect(try await Self.omissionCodes(scenario, on: app) == (isOmitted ? ["provider-omission.measured-ahead"] : []))
        }
    }

    /// Each correction is a new version of the same source record, also when it restores an earlier value.
    @Test
    func correctedValuesReplaceTheCurrentVersionInStudyDataAndExports() async throws {
        let token = TestApp.Token.researcher(groups: FrozenStudyExportTests.groups)
        try await TestApp.withApp(token: token, grantorAuthority: FrozenStudyExportTests.live) { app, bearer in
            let scenario = try await Self.start(on: app)
            let study = scenario.prepared.studyIDs[0]
            for (index, value) in [725, 815, 725].enumerated() {
                let offset = 1000 * TimeInterval(index + 1)
                await scenario.account.store(1, measured: scenario.time(-60), at: scenario.time(offset - 10), value: value)
                try await scenario.run(at: offset)
                #expect(try await Self.grants(scenario, on: app) == 1)
                #expect(try await Self.grants(scenario, on: app, currentOnly: false) == index + 1)
                #expect(try await ProviderRetainedFixture.count("clinical_source_records", on: app) == 1)
                let exported = try await Self.export(study, on: app, bearer: bearer)
                #expect(exported.contains("72.5") == (value == 725))
                #expect(exported.contains("81.5") == (value == 815))
            }
        }
    }

    /// The pages of an interrupted pass can have shifted, so it begins again, and still sends the same start.
    @Test(arguments: Interruption.allCases)
    func anInterruptedPassBeginsAgainWithTheSameStart(interruption: Interruption) async throws {
        try await TestApp.withApp { app, _ in
            let scenario = try await WithingsAccountFixture.prepare(on: app, pageSize: 1)
            try await scenario.run(at: 0)
            try await scenario.run(at: 1)
            for id in 1...3 { await scenario.account.store(Int64(id), measured: scenario.time(-60), at: scenario.time(100)) }
            try await scenario.run(at: 1000)
            #expect(try await scenario.status(on: app).acceptedThrough == scenario.base)
            try await TestDatabase.withRestartedApplication(app) { reopened in
                let restarted = try scenario.reopened(on: reopened)
                switch interruption {
                case .failure:
                    await restarted.account.fail(522)
                    await #expect(throws: ProviderFailure.transient) { try await restarted.collect(at: 1001) }
                case .delay:
                    break
                case .crash:
                    let connection = restarted.prepared.connection.id
                    _ = try #require(try await restarted.worker.prepare(connectionID: connection, now: restarted.time(1001)))
                    try await restarted.expireLease(at: 1301, on: reopened)
                }
                await restarted.account.store(3, measured: restarted.time(-60), at: restarted.time(1200), value: 815)
                for offset in [1700.0, 1701, 1702] { try await restarted.run(at: offset) }
                #expect(try await Self.grants(restarted, on: reopened) == 3)
                #expect(try await restarted.status(on: reopened).acceptedThrough == restarted.time(1700))
                #expect(try await ProviderRetainedFixture.count("provider_staged_records", on: reopened) == 3)
                let feed = await restarted.account.queries.filter { $0["lastupdate"] != nil }
                #expect(feed.suffix(3).map { $0["offset"] } == [nil, "1", "2"])
                #expect(Set(Self.starts(feed)).count == 1)
            }
        }
    }

    /// The first page succeeds on every attempt, which must neither reset the backoff nor hide the failure.
    @Test
    func aLaterPageThatAlwaysFailsBacksOffAndStaysVisible() async throws {
        try await TestApp.withApp { app, _ in
            let scenario = try await WithingsAccountFixture.prepare(on: app, pageSize: 1)
            try await scenario.run(at: 0)
            try await scenario.run(at: 1)
            for id in 1...2 { await scenario.account.store(Int64(id), measured: scenario.time(-60), at: scenario.time(100)) }
            var start = 1000.0
            for delay in [60.0, 120, 240] {
                try await scenario.run(at: start)
                await scenario.account.fail(522)
                await #expect(throws: ProviderFailure.transient) { try await scenario.collect(at: start + 1) }
                #expect(try await scenario.status(on: app).attempt?.outcome == .transientFailure)
                #expect(try await !scenario.collect(at: start + delay))
                start += delay + 1
            }
            try await scenario.run(at: start)
            #expect(try await scenario.status(on: app).attempt?.outcome == .transientFailure)
            try await scenario.run(at: start + 1)
            #expect(try await scenario.status(on: app).attempt?.outcome == .accepted)
            #expect(try await Self.grants(scenario, on: app) == 2)
        }
    }

    /// A first page that succeeds late describes a late time, so its cutoff must be late as well.
    @Test
    func aDelayedFirstPageAcceptsWhatWasMeasuredWhileItFailed() async throws {
        try await TestApp.withApp { app, _ in
            let scenario = try await Self.start(on: app)
            await scenario.account.fail(522)
            await #expect(throws: ProviderFailure.transient) { try await scenario.collect(at: 1000) }
            await scenario.account.store(1, measured: scenario.time(4000), at: scenario.time(4010))
            try await scenario.run(at: 3 * Self.day)
            #expect(try await Self.grants(scenario, on: app) == 1)
        }
    }

    /// A device whose clock is ahead stored this before the feed's first start, so only the history of the window finds it.
    @Test
    func aMeasurementDatedAheadAndStoredBeforeTheFeedIsAnOmission() async throws {
        try await TestApp.withApp { app, _ in
            let scenario = try await WithingsAccountFixture.prepare(on: app, base: Date())
            await scenario.account.store(1, measured: scenario.time(5000), at: scenario.time(-2 * Self.day))
            await scenario.account.store(2, measured: scenario.time(5000), at: scenario.time(-100))
            try await scenario.run(at: 0)
            #expect(try await Self.omissionCodes(scenario, on: app).isEmpty)
            try await scenario.run(at: 1)
            #expect(try await Self.omissionCodes(scenario, on: app) == ["provider-omission.measured-ahead"])
            #expect(try await Self.grants(scenario, on: app) == 0)
        }
    }

    @Test
    func rateLimitsAreRetriedWithoutLimitAndLoseNothing() async throws {
        try await TestApp.withApp { app, _ in
            let scenario = try await WithingsAccountFixture.prepare(on: app)
            await scenario.account.store(1, measured: scenario.time(-60), at: scenario.time(-30))
            let connection = scenario.prepared.connection
            let store = ProviderWorkerStore(database: app.db, registrationIDs: [connection.registrationID], minimumDispatchInterval: 1)
            let service = ProviderWorkerService(store: store, workers: [.withings: scenario.worker])
            let failures = 20
            await scenario.account.fail(601, times: failures)
            for index in 0..<failures {
                #expect(try await service.tick(now: scenario.time(TimeInterval(index) * 90_000)))
                #expect(try await scenario.status(on: app).attempt?.outcome == .transientFailure)
            }
            #expect(try await scenario.status(on: app).history == .failing)
            for index in 0..<2 {
                let resumed = TimeInterval(failures) * 90_000 + 10 * TimeInterval(index)
                await scenario.account.setClock(scenario.time(resumed))
                #expect(try await service.tick(now: scenario.time(resumed)))
            }
            let status = try await scenario.status(on: app)
            #expect(status.history == .complete && status.attempt?.outcome == .accepted)
            #expect(try await Self.grants(scenario, on: app) == 1)
        }
    }

    @Test(arguments: [100, 200, 401])
    func aRefusedTokenRequiresReauthorizationAndTheFeedResumesAfterIt(status: Int) async throws {
        try await TestApp.withApp { app, _ in
            let scenario = try await Self.start(on: app)
            await scenario.account.fail(status)
            await #expect(throws: ProviderFailure.reauthorizationRequired) { try await scenario.collect(at: 1000) }
            #expect(try await scenario.status(on: app).state == .active)
            // The token is refreshed next. The link ends when that stays refused while another link is refreshed.
            await scenario.authorization.setRefreshFailure(ProviderFailure.reauthorizationRequired)
            await #expect(throws: ProviderFailure.reauthorizationRequired) { try await scenario.collect(at: 1100) }
            #expect(try await scenario.status(on: app).state == .active)
            try await ProviderFixture.refreshAnotherLink(on: app.db)
            await #expect(throws: ProviderFailure.reauthorizationRequired) { try await scenario.collect(at: 1300) }
            let refused = try await scenario.status(on: app)
            #expect(refused.state == .reauthorizationRequired && refused.requiresReauthorization)
            #expect(refused.attempt?.outcome == .authorizationChanged)
            #expect(try await !scenario.collect(at: 2000))
            await scenario.account.store(1, measured: scenario.time(1500), at: scenario.time(1510))

            let connection = try await scenario.reconnect(on: app)
            #expect(connection.id == refused.id && connection.state == .active)
            // The account is linked again in the present, which is 40 days after the scenario began.
            try await scenario.run(at: 41 * Self.day)
            #expect(try await Self.grants(scenario, on: app) == 1)
            #expect(await Set(Self.starts(scenario.account.queries)).count == 1)
        }
    }
}
