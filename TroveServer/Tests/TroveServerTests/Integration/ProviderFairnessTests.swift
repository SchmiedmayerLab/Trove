//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import SQLKit
import Testing
@testable import TroveServer
import Vapor


/// Several participants share the dispatch budget of one provider registration.
struct ProviderFairnessTests {
    /// Accounts without measurements. The access token names the account, whose feed has the given number of pages.
    private actor Accounts {
        struct Request: Sendable {
            let account: String
            /// The page of the feed, or nil for a history range.
            let page: Int?
            let time: Date
        }

        private let pages: [String: Int]
        private var clock = Date()
        private(set) var requests: [Request] = []

        init(pages: [String: Int]) { self.pages = pages }

        func setClock(_ date: Date) { clock = date }

        func reply(account: String?, body: Data) throws -> Data {
            let account = try #require(account)
            let query = try #require(URLComponents(string: "?" + String(decoding: body, as: UTF8.self))?.queryItems)
            let isFeed = query.contains { $0.name == "lastupdate" }
            let page = query.first { $0.name == "offset" }?.value.flatMap(Int.init) ?? 0
            let pageCount = try #require(pages[account])
            let isLast = !isFeed || page + 1 >= pageCount
            requests.append(.init(account: account, page: isFeed ? page : nil, time: clock))
            return try JSONSerialization.data(withJSONObject: [
                "status": 0,
                "body": [
                    "updatetime": Int64(clock.timeIntervalSince1970), "timezone": "UTC", "more": isLast ? 0 : 1,
                    "offset": isLast ? 0 : page + 1, "measuregrps": [String]()
                ] as [String: Any]
            ])
        }
    }

    /// Adds a participant of the first study with an own account at the provider.
    private static func connect(
        _ account: String, to first: ProviderIngestionFixture.Prepared, authorization: ProviderFixture.Authorization, on app: Application
    ) async throws -> UUID {
        let participant = try await ParticipantFixtures.createParticipant(on: app.db, identityProviderId: account)
        await authorization.setAccount(account)
        let service = try ProviderFixture.service(on: app, authorization: authorization)
        try await AuthContext.$current.withValue(StudyLifecycleFixture.participant(account)) {
            let enrollment = try await app.grove[ParticipantEnrollmentService.self].enroll(studyId: first.studyIDs[0], invitationCode: nil)
            _ = try await ClinicalEventStoreTests.acceptConsent(enrollmentID: enrollment.requireID(), on: app)
            let intent = try await service.start(registrationID: first.connection.registrationID, redirectID: "native")
            _ = try await service.complete(id: intent.id, state: ProviderFixture.state(intent), code: "synthetic-code")
        }
        return try participant.requireID()
    }

    private static func check(_ requests: [Accounts.Request], ordinary: [String], accounts: Set<String>) throws {
        #expect(requests.count == 120)
        let feeds = Dictionary(grouping: requests.filter { $0.page != nil }, by: \.account)
        for account in ordinary {
            let served = feeds[account]?.count ?? 0
            #expect(served >= 4, "\(account)")
        }
        // Each pass continues from page to page and never begins again.
        for account in accounts.subtracting(ordinary) {
            let pages = try #require(feeds[account]).compactMap(\.page)
            #expect(pages == Array(0..<pages.count), "\(account)")
        }
        let several = try #require(feeds["several-pages"])
        #expect(several.count == 5)
        let duration = try #require(several.last).time.timeIntervalSince(several[0].time)
        #expect(duration < ProviderCheckpoint.maximumPageDelay)
        let histories = Set(requests.filter { $0.page == nil }.map(\.account))
        #expect(histories == accounts)
    }

    /// Connects every account to one study and calls the worker once per interval. The feeds of the waking accounts are due at every call.
    private static func requests(
        pages: [String: Int], dispatches: Int, interval: TimeInterval, waking: Set<String> = []
    ) async throws -> [Accounts.Request] {
        let accounts = Accounts(pages: pages)
        try await TestApp.withApp { app, _ in
            let names = pages.keys.sorted()
            let authorization = ProviderFixture.Authorization()
            await authorization.setCredentialLifetime(864_000)
            await authorization.useAccountTokens()
            await authorization.setAccount(names[0])
            let first = try await ProviderIngestionFixture.prepare(
                on: app, authorization: authorization, measurementStarts: [Date().addingTimeInterval(-3600)]
            )
            var waiting: [UUID] = []
            for account in names.dropFirst() {
                let participant = try await Self.connect(account, to: first, authorization: authorization, on: app)
                if waking.contains(account) { waiting.append(participant) }
            }
            let worker = try ProviderIngestionFixture.worker(
                on: app,
                prepared: first,
                authorization: authorization,
                transport: .init { _, body, bearer, _ in try await accounts.reply(account: bearer, body: body) },
                validator: ClinicalEventBatchTests.validator()
            )
            let store = ProviderWorkerStore(
                database: app.db, registrationIDs: [first.connection.registrationID], minimumDispatchInterval: interval
            )
            let service = ProviderWorkerService(store: store, workers: [.withings: worker])
            let start = Date()
            for index in 0..<dispatches {
                let now = start.addingTimeInterval(interval * TimeInterval(index))
                await accounts.setClock(now)
                for participant in waiting {
                    try await ProviderCheckpointStore.wake(participantID: participant, now: now, on: ProviderSQL.sql(app.db))
                }
                let hasWorked = try await service.tick(now: now)
                #expect(hasWorked)
            }
        }
        return await accounts.requests
    }

    /// Two accounts report another page after every page. The other feeds become due again as soon as they are served.
    @Test
    func endlessPassesNeitherStarveOtherAccountsNorInterruptAnOrdinaryPass() async throws {
        let ordinary = (1...6).map { "ordinary-\($0)" }
        let pages = ordinary.reduce(into: ["endless-1": Int.max, "endless-2": Int.max, "several-pages": 5]) { $0[$1] = 1 }
        // Ten minutes with one dispatch every five seconds.
        let requests = try await Self.requests(pages: pages, dispatches: 120, interval: 5, waking: Set(ordinary))
        try Self.check(requests, ordinary: ordinary, accounts: Set(pages.keys))
    }

    /// The accounts need more dispatches than there are, and every offset expires after ten of them. Six endless passes alone
    /// would take every dispatch to keep their offsets, so ordinary feeds are served only after the first hours.
    @Test(arguments: [(endless: 2, ordinary: 8, dispatches: 120), (endless: 6, ordinary: 4, dispatches: 260)])
    func exhaustedBudgetLetsEveryOrdinaryPassFinishWithoutStartingAgain(endless: Int, ordinary count: Int, dispatches: Int) async throws {
        let ordinary = (1...count).map { "ordinary-\($0)" }
        let pages = Dictionary(uniqueKeysWithValues: (1...endless).map { ("endless-\($0)", Int.max) } + ordinary.map { ($0, 3) })
        let requests = try await Self.requests(pages: pages, dispatches: dispatches, interval: 60)
        for account in ordinary {
            let served = requests.filter { $0.account == account }.compactMap(\.page)
            #expect(served.count >= 3, "\(account)")
            #expect(served == served.indices.map { $0 % 3 }, "\(account)")
        }
    }
}
