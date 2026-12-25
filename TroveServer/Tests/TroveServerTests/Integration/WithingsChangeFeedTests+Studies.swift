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


extension WithingsChangeFeedTests {
    private static func finish(_ scenario: WithingsAccountFixture, from start: TimeInterval) async throws -> Int {
        for index in 0..<100 {
            guard try await scenario.collect(at: start + TimeInterval(index)) else {
                return index
            }
        }
        Issue.record("The connection still has due work")
        return 100
    }

    /// Current data comes first. History then reaches the start of UNIX time, newer half first, without paging.
    @Test
    func allHistoryStartsWithCurrentDataAndEndsAtTheProviderFloor() async throws {
        try await TestApp.withApp { app, _ in
            let scenario = try await WithingsAccountFixture.prepare(on: app, hasAllHistory: true, pageSize: 2)
            let stored = scenario.time(-1_000_000)
            let dates = [86_400, 1_240_000_000, 1_420_000_000, 1_600_000_000].map { Date(timeIntervalSince1970: $0) } + [scenario.time(-2_000_000)]
            for (index, date) in dates.enumerated() { await scenario.account.store(Int64(index + 1), measured: date, at: stored) }
            await scenario.account.store(9, measured: scenario.time(-60), at: scenario.time(-30))
            try await scenario.run(at: 0)
            #expect(try await Self.grants(scenario, on: app) == 1)
            let first = try await scenario.status(on: app)
            #expect(first.acceptedThrough == scenario.base && first.history == .loading)

            let requests = try await Self.finish(scenario, from: 1)
            #expect(requests < 20)
            #expect(try await Self.grants(scenario, on: app) == 6)
            #expect(try await scenario.status(on: app).history == .complete)
            let ranges = await scenario.account.queries.compactMap { $0["startdate"].flatMap(Int64.init) }
            #expect(ranges.first == 0 && ranges.last == 0)
            #expect(ranges.dropFirst().first ?? 0 > 0)
        }
    }

    /// More groups in one second than one answer holds cannot be divided. That range fails, and nothing else waits for it.
    @Test
    func aSecondThatDoesNotFitFailsVisiblyWithoutHoldingOtherWork() async throws {
        try await TestApp.withApp { app, _ in
            let scenario = try await WithingsAccountFixture.prepare(on: app, pageSize: 2)
            let stored = scenario.time(-1_000_000)
            for id in 1...3 { await scenario.account.store(Int64(id), measured: scenario.time(-600), at: stored) }
            await scenario.account.store(4, measured: scenario.time(-3000), at: stored)
            try await scenario.run(at: 0)
            for index in 1..<200 { _ = try? await scenario.collect(at: TimeInterval(index)) }
            #expect(try await Self.grants(scenario, on: app) == 1)
            let failing = try await scenario.status(on: app)
            #expect(failing.history == .failing && failing.attempt?.outcome == .accepted)
            await scenario.account.store(5, measured: scenario.time(100), at: scenario.time(110))
            for index in 0..<5 { _ = try? await scenario.collect(at: 1000 + TimeInterval(index)) }
            #expect(try await Self.grants(scenario, on: app) == 2)
        }
    }

    /// The feed passed a group that no consent covered. A study that joins later with a wider window gets it as history.
    @Test
    func studiesOnOneConnectionKeepTheirOwnWindows() async throws {
        try await TestApp.withApp { app, _ in
            let scenario = try await WithingsAccountFixture.prepare(on: app, windows: [-3600, -600])
            try await scenario.run(at: 0)
            try await scenario.run(at: 1)
            await scenario.account.store(1, measured: scenario.time(-1800), at: scenario.time(100))
            await scenario.account.store(2, measured: scenario.time(-86_400), at: scenario.time(100))
            for offset in [1000.0, 100_000, 200_000] { try await scenario.run(at: offset) }
            #expect(try await Self.grants(scenario, on: app, study: 0) == 1)
            #expect(try await Self.grants(scenario, on: app, study: 1) == 0)
            #expect(try await ProviderRetainedFixture.count("clinical_events", on: app) == 1)

            let joined = try await ProviderRetainedFixture.addStudy(
                on: app,
                prepared: scenario.prepared,
                registrationID: scenario.prepared.connection.registrationID,
                start: scenario.time(-172_800)
            )
            let waiting = try await scenario.status(on: app)
            #expect(waiting.acceptedThrough == nil && waiting.history == .loading)
            // Retained records first, then a pass that carries the new window, then its history.
            for offset in [201_000.0, 201_001, 201_002] { try await scenario.run(at: offset) }
            #expect(try await ClinicalEventStore(database: app.db).effectiveGrantCount(studyID: joined.studyID) == 2)
            #expect(try await Self.grants(scenario, on: app, study: 0) == 1)
            #expect(try await Self.grants(scenario, on: app, study: 1) == 0)
            let complete = try await scenario.status(on: app)
            #expect(complete.acceptedThrough == scenario.time(201_001) && complete.history == .complete)
        }
    }

    /// Bytes staged for a study whose participant then withdraws are deleted, and the other study loses nothing.
    @Test(arguments: [1, 2])
    func withdrawalDeletesStagedBytesThatNoConsentCovers(withdrawals: Int) async throws {
        try await TestApp.withApp { app, _ in
            let scenario = try await WithingsAccountFixture.prepare(on: app, windows: [-3600, -600])
            try await scenario.run(at: 0)
            try await scenario.run(at: 1)
            await scenario.account.store(1, measured: scenario.time(-1800), at: scenario.time(100))
            await scenario.account.store(2, measured: scenario.time(-60), at: scenario.time(100))
            let interruption = Interruptor(after: 2) { throw CancellationError() }
            let interrupted = try scenario.reopened(on: app, validator: ClinicalEventBatchTests.validator { try await interruption.check() })
            await #expect(throws: CancellationError.self) { try await interrupted.collect(at: 1000) }
            #expect(try await ProviderRetainedFixture.count("provider_staged_records", on: app) == 2)

            try await scenario.expireLease(at: 1300, on: app)
            for study in 0..<withdrawals { try await scenario.withdraw(study, on: app) }
            #expect(try await scenario.collect(at: 1400) == (withdrawals == 1))
            let accepted = 2 - withdrawals
            #expect(try await ProviderRetainedFixture.count("provider_staged_records", on: app) == accepted)
            #expect(try await ProviderRetainedFixture.count("clinical_events", on: app) == accepted)
            #expect(try await Self.grants(scenario, on: app, study: 1) == accepted)
            let status = try await scenario.status(on: app)
            #expect(status.acceptedThrough == (withdrawals == 1 ? scenario.time(1000) : nil))
            #expect(status.attempt?.outcome == (withdrawals == 1 ? .accepted : .noCurrentDemand))
            // The page was finished from storage or dropped, never requested again.
            #expect(await scenario.account.queries.count == 3)

            if withdrawals == 1 { try await scenario.withdraw(1, on: app) }
            await scenario.account.store(3, measured: scenario.time(-60), at: scenario.time(1500))
            #expect(try await !scenario.collect(at: 5000))
            #expect(try await !scenario.collect(at: 90_000))
            #expect(await scenario.account.queries.count == 3)
        }
    }

    /// A device can upload and a person can correct a value after the enrollment ended. Both reach the studies until they close.
    @Test
    func lateDataAndCorrectionsOfEndedEnrollmentsArriveUntilTheStudiesClose() async throws {
        try await TestApp.withApp { app, _ in
            let scenario = try await WithingsAccountFixture.prepare(on: app, base: Date())
            try await scenario.run(at: 0)
            try await scenario.run(at: 1)
            try await scenario.endEnrollments(on: app)
            try await scenario.run(at: 1000)
            await scenario.account.store(1, measured: scenario.time(-60), at: scenario.time(5000))
            await scenario.account.store(2, measured: scenario.time(4000), at: scenario.time(5000))
            #expect(try await !scenario.collect(at: 1899))
            try await scenario.run(at: 5900)
            #expect(try await Self.grants(scenario, on: app) == 1)
            #expect(try await ProviderRetainedFixture.count("clinical_events", on: app) == 1)

            // A correction long after the end becomes the current version in both ended enrollments.
            let late = 60.0 * 86_400
            await scenario.account.store(1, measured: scenario.time(-60), at: scenario.time(late - 100), value: 815)
            try await scenario.run(at: late)
            #expect(try await ProviderRetainedFixture.count("clinical_events", on: app) == 2)
            for study in 0...1 {
                #expect(try await Self.grants(scenario, on: app, study: study) == 1)
                #expect(try await Self.grants(scenario, on: app, study: study, currentOnly: false) == 2)
            }
            for study in scenario.prepared.studyIDs { try await StudyLifecycleFixture.closeDataCollection(study, on: app.db) }
            await scenario.account.store(3, measured: scenario.time(-60), at: scenario.time(late + 100))
            #expect(try await !scenario.collect(at: late + 2 * 86_400))
            // The account stays linked for a later study.
            let connection = try await ProviderSQL.connection(scenario.prepared.connection.id, on: app.db)
            #expect(connection.status == .active && connection.credentialEnvelope != nil)
            #expect(try await ProviderRetainedFixture.count("clinical_events", on: app) == 2)
        }
    }

    /// The history of a window is dropped while no consent needs it. When the window returns before the feed runs again, its
    /// history is requested again. The new consent makes the feed due at once.
    @Test(arguments: [false, true])
    func aWindowThatReturnsBeforeTheFeedRunsGetsItsHistoryAgain(isWithdrawn: Bool) async throws {
        try await TestApp.withApp { app, _ in
            let scenario = try await WithingsAccountFixture.prepare(on: app, base: Date())
            await scenario.account.store(1, measured: scenario.time(-60), at: scenario.time(-1_000_000))
            try await scenario.run(at: 0)
            #expect(try await scenario.status(on: app).history == .loading)
            for study in 0...1 {
                if isWithdrawn {
                    try await scenario.withdraw(study, on: app)
                } else {
                    try await StudyLifecycleFixture.closeDataCollection(scenario.prepared.studyIDs[study], on: app.db)
                }
            }
            // Only the history is due here.
            #expect(try await !scenario.collect(at: 1))
            let joined = try await ProviderRetainedFixture.addStudy(
                on: app,
                prepared: scenario.prepared,
                registrationID: scenario.prepared.connection.registrationID,
                start: scenario.time(-7200)
            )
            #expect(try await scenario.status(on: app).history == .loading)
            // The feed would otherwise be due at 900.
            for offset in [600.0, 601] { try await scenario.run(at: offset) }
            #expect(try await ClinicalEventStore(database: app.db).effectiveGrantCount(studyID: joined.studyID) == 1)
            #expect(try await scenario.status(on: app).history == .complete)
        }
    }

    /// The feed keeps running every 15 minutes once every enrollment has ended.
    @Test
    func endedEnrollmentsKeepTheCadence() async throws {
        try await TestApp.withApp { app, _ in
            let scenario = try await WithingsAccountFixture.prepare(on: app, base: Date())
            try await scenario.run(at: 0)
            try await scenario.run(at: 1)
            try await scenario.endEnrollments(on: app, studies: [0])
            for offset in [1000.0, 1901, 2802] { try await scenario.run(at: offset) }
            try await scenario.endEnrollments(on: app, studies: [1])
            try await scenario.run(at: 3703)
            #expect(try await !scenario.collect(at: 4602))
            try await scenario.run(at: 4603)
        }
    }

    /// Collection closes while a page is validated, before or after it was stored. Nothing of it is accepted or kept.
    @Test(arguments: [0, 1])
    func aPageInFlightIsDroppedWhenTheStudiesClose(validations: Int) async throws {
        try await TestApp.withApp { app, _ in
            let scenario = try await Self.start(on: app)
            await scenario.account.store(1, measured: scenario.time(-60), at: scenario.time(100))
            let closure = Interruptor(after: validations) {
                for study in scenario.prepared.studyIDs where try await StudyLifecycle.current(studyID: study, on: app.db, lock: nil).collectsData {
                    try await StudyLifecycleFixture.closeDataCollection(study, on: app.db)
                }
            }
            let closing = try scenario.reopened(on: app, validator: ClinicalEventBatchTests.validator { try await closure.check() })
            await #expect(throws: ProviderFailure.scopeLost) { try await closing.collect(at: 1000) }
            let requests = await scenario.account.queries.count
            #expect(try await !scenario.collect(at: 1100))
            #expect(await scenario.account.queries.count == requests)
            for table in ["provider_staged_records", "clinical_events"] {
                #expect(try await ProviderRetainedFixture.count(table, on: app) == 0)
            }
            let status = try await scenario.status(on: app)
            #expect(status.state == .active && status.attempt?.outcome == .noCurrentDemand)
        }
    }

    /// An account without a study stays linked and is not read. A study that starts later uses the same connection and gets
    /// everything inside its own window, also what Withings stored while nothing was collected.
    @Test(arguments: [false, true])
    func aLaterStudyReusesTheConnectionAndMissesNothingFromTheIdleTime(isWithdrawn: Bool) async throws {
        try await TestApp.withApp { app, _ in
            let scenario = try await Self.start(on: app)
            await scenario.account.store(1, measured: scenario.time(-60), at: scenario.time(100))
            try await scenario.run(at: 1000)
            let linked = try await ProviderSQL.connection(scenario.prepared.connection.id, on: app.db)
            let requests = await scenario.account.queries.count
            for study in 0...1 {
                if isWithdrawn {
                    try await scenario.withdraw(study, on: app)
                } else {
                    try await StudyLifecycleFixture.closeDataCollection(scenario.prepared.studyIDs[study], on: app.db)
                }
            }

            // Measured while idle, uploaded while idle from before the first studies, and outside every window.
            let day = 86_400.0
            await scenario.account.store(2, measured: scenario.time(5 * day), at: scenario.time(5 * day + 10))
            await scenario.account.store(3, measured: scenario.time(-2 * day), at: scenario.time(10 * day))
            await scenario.account.store(4, measured: scenario.time(-30 * day), at: scenario.time(10 * day))
            for offset in [2000, 10 * day, 20 * day] { #expect(try await !scenario.collect(at: offset)) }
            #expect(await scenario.account.queries.count == requests)
            #expect(try await ProviderRetainedFixture.count("clinical_events", on: app) == 1)
            #expect(try await scenario.status(on: app).state == .active)

            let later = try await ProviderRetainedFixture.addStudy(
                on: app, prepared: scenario.prepared, registrationID: linked.registrationID, start: scenario.time(-3 * day)
            )
            // The retained record, a feed pass that carries the new window, and its history.
            for offset in [1000.0, 1001, 1002, 2000] { try await scenario.run(at: 21 * day + offset) }
            #expect(try await ClinicalEventStore(database: app.db).effectiveGrantCount(studyID: later.studyID) == 3)
            #expect(try await ProviderRetainedFixture.count("clinical_events", on: app) == 3)
            #expect(try await scenario.status(on: app).history == .complete)
            let reused = try await ProviderSQL.connection(linked.id, on: app.db)
            #expect(reused.generation == linked.generation && reused.credentialVersion == linked.credentialVersion)
        }
    }

    /// The scheduler reads the clock before it waits for the enrollment lock. A consent can commit in between.
    @Test
    func aConsentCommittedAfterTheStepBeganIsCurrent() async throws {
        try await TestApp.withApp { app, _ in
            let before = Date()
            let scenario = try await WithingsAccountFixture.prepare(on: app)
            await scenario.account.store(1, measured: before.addingTimeInterval(-60), at: before)
            #expect(try await scenario.worker.run(connectionID: scenario.prepared.connection.id, now: before))
            #expect(try await Self.grants(scenario, on: app) == 1)
        }
    }

    /// One request asks for every demanded measure, and each study receives only its own source.
    @Test
    func oneRequestServesAllSourcesOfTheConnection() async throws {
        try await TestApp.withApp { app, _ in
            let scenario = try await WithingsAccountFixture.prepare(
                on: app, registrationTokens: ["getmeas:11"], otherSource: (.bloodPressure, "getmeas:9+10")
            )
            await scenario.account.store(1, measured: scenario.time(-60), measures: [1: 725], at: scenario.time(-50))
            await scenario.account.store(2, measured: scenario.time(-60), measures: [9: 800, 10: 1200, 11: 600], at: scenario.time(-50))
            try await scenario.run(at: 0)
            try await scenario.run(at: 1)
            #expect(await scenario.account.queries.map { $0["meastypes"] } == ["1,9,10", "1,9,10"])
            #expect(try await ProviderRetainedFixture.count("clinical_events", on: app) == 2)
            #expect(try await Self.grants(scenario, on: app, study: 0) == 1)
            #expect(try await Self.grants(scenario, on: app, study: 1) == 1)
            #expect(try await Self.omissionCodes(scenario, on: app).isEmpty)
        }
    }

    /// Both kinds of work stay due here. Every fourth dispatch goes to history, the others to current data.
    @Test
    func currentDataCannotStarveHistory() async throws {
        try await TestApp.withApp { app, _ in
            let scenario = try await WithingsAccountFixture.prepare(on: app, pageSize: 1)
            for id in 1...20 {
                await scenario.account.store(Int64(id), measured: scenario.time(-100 * TimeInterval(id)), at: scenario.time(-1_000_000))
            }
            let store = ProviderWorkerStore(
                database: app.db, registrationIDs: [scenario.prepared.connection.registrationID], minimumDispatchInterval: 1
            )
            let service = ProviderWorkerService(store: store, workers: [.withings: scenario.worker])
            for index in 0..<8 {
                await scenario.account.setClock(scenario.time(900 * TimeInterval(index)))
                #expect(try await service.tick(now: scenario.time(900 * TimeInterval(index))))
            }
            let isCurrent = await scenario.account.queries.map { $0["lastupdate"] != nil }
            #expect(isCurrent == [true, true, true, false, true, true, true, false])
        }
    }

    /// A feed returns every changed group of the account. Only one inside a consented window can stop it.
    @Test(arguments: [false, true])
    func anUnreadableGroupStopsTheFeedOnlyInsideAConsentedWindow(isInside: Bool) async throws {
        try await TestApp.withApp { app, _ in
            let scenario = try await Self.start(on: app)
            await scenario.account.store(
                1, measured: scenario.time(isInside ? -60 : -86_400), measures: [1: 700], at: scenario.time(100), damage: ["attrib": "unreadable"]
            )
            await scenario.account.store(2, measured: scenario.time(-60), at: scenario.time(100))
            if isInside {
                await #expect(throws: ProviderFailure.invalidPayload) { try await scenario.collect(at: 1000) }
                #expect(try await scenario.status(on: app).attempt?.outcome == .sourceFailure)
                #expect(try await scenario.status(on: app).acceptedThrough == scenario.base)
                await scenario.account.store(1, measured: scenario.time(-60), at: scenario.time(1010))
                try await scenario.run(at: 1100)
                #expect(try await Self.grants(scenario, on: app) == 2)
            } else {
                try await scenario.run(at: 1000)
                #expect(try await Self.grants(scenario, on: app) == 1)
            }
            #expect(try await scenario.status(on: app).attempt?.outcome == .accepted)
        }
    }

    /// Deleting a measure changes its group. What is missing is recorded, and the rest of the page is accepted.
    @Test
    func aGroupWithoutARequestedMeasureIsAnOmissionAndDoesNotStopTheFeed() async throws {
        try await TestApp.withApp { app, _ in
            let scenario = try await WithingsAccountFixture.prepare(on: app, profile: .bloodPressure, token: "getmeas:9+10")
            await scenario.account.store(1, measured: scenario.time(-60), measures: [9: 800], at: scenario.time(-50))
            await scenario.account.store(2, measured: scenario.time(-60), measures: [9: 800, 10: 1200], at: scenario.time(-50))
            await scenario.account.store(3, measured: scenario.time(-60), measures: [:], at: scenario.time(-50))
            try await scenario.run(at: 0)
            #expect(try await ProviderRetainedFixture.count("clinical_events", on: app) == 1)
            #expect(try await Self.omissionCodes(scenario, on: app) == ["provider-omission.missing-required-evidence"])
            let query: SQLQueryString = "SELECT excluded_rows FROM provider_checkpoints WHERE purpose = 'changes'"
            let row = try #require(try await ProviderSQL.sql(app.db).raw(query).first())
            #expect(try row.decode(column: "excluded_rows", as: Int.self) == 1)

            // The accepted record stays, because Trove has no retraction for a provider. The change itself is visible.
            await scenario.account.store(2, measured: scenario.time(-60), measures: [:], at: scenario.time(500))
            try await scenario.run(at: 1000)
            #expect(try await Self.grants(scenario, on: app) == 1)
            #expect(try await Set(Self.omissionCodes(scenario, on: app))
                == ["provider-omission.missing-required-evidence", "provider-omission.withdrawn-by-source"])
        }
    }

    /// The documented rule of `StudyDataQuery.eligibleOutputs`: a study never falls back to an older version when it was not
    /// granted the current one. A study that closed collection therefore loses a record that is corrected afterwards.
    @Test
    func aCorrectionForAnotherStudyRemovesTheRecordFromAClosedStudy() async throws {
        try await TestApp.withApp { app, _ in
            let scenario = try await Self.start(on: app)
            await scenario.account.store(1, measured: scenario.time(-60), at: scenario.time(100))
            try await scenario.run(at: 1000)
            #expect(try await Self.grants(scenario, on: app, study: 0) == 1)
            try await StudyLifecycleFixture.closeDataCollection(scenario.prepared.studyIDs[0], on: app.db)
            await scenario.account.store(1, measured: scenario.time(-60), at: scenario.time(1500), value: 815)
            try await scenario.run(at: 2000)
            #expect(try await Self.grants(scenario, on: app, study: 0) == 0)
            #expect(try await Self.grants(scenario, on: app, study: 0, currentOnly: false) == 1)
            #expect(try await Self.grants(scenario, on: app, study: 1) == 1)
        }
    }
}
