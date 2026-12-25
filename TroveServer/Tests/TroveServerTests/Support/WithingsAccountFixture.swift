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


/// A synthetic Withings account that answers `getmeas` as documented: `lastupdate` selects groups created or modified after
/// a time, `startdate` and `enddate` select by measurement time, and `more` and `offset` page the result.
actor WithingsAccount {
    struct Group: Sendable {
        let id: Int64
        let measured: Date
        let created: Date
        let modified: Date
        let measures: [Int: Int]
        /// Replaces the documented members, to test an answer that cannot be read.
        var damage: [String: String] = [:]
    }

    private var groups: [Group] = []
    private var statuses: [Int] = []
    private var clock = Date()
    /// How far the account's clock differs from the server's.
    private var skew: TimeInterval = 0
    private(set) var queries: [[String: String]] = []
    let pageSize: Int

    init(pageSize: Int = 100) { self.pageSize = pageSize }

    private static func json(_ group: Group) -> [String: Any] {
        let documented: [String: Any] = [
            "grpid": group.id, "attrib": 0, "category": 1,
            "date": Int64(group.measured.timeIntervalSince1970),
            "created": Int64(group.created.timeIntervalSince1970),
            "modified": Int64(group.modified.timeIntervalSince1970),
            "measures": group.measures.sorted { $0.key < $1.key }.map { ["type": $0.key, "value": $0.value, "unit": -1] }
        ]
        return documented.merging(group.damage as [String: Any]) { _, damaged in damaged }
    }

    /// Creates a group or replaces its content, as an upload, a manual entry or a correction does.
    func store(_ id: Int64, measured: Date, at modified: Date, value: Int = 725) {
        store(id, measured: measured, measures: [1: value], at: modified)
    }

    func store(_ id: Int64, measured: Date, measures: [Int: Int], at modified: Date, damage: [String: String] = [:]) {
        let created = groups.first { $0.id == id }?.created ?? modified
        groups.removeAll { $0.id == id }
        groups.append(.init(id: id, measured: measured, created: created, modified: modified, measures: measures, damage: damage))
    }

    func setClock(_ date: Date) { clock = date.addingTimeInterval(skew) }
    func setSkew(_ seconds: TimeInterval) { skew = seconds }
    func fail(_ status: Int, times: Int = 1) { statuses += Array(repeating: status, count: times) }

    func reply(endpoint: ProviderHTTPTransport.Endpoint, body: Data) throws -> Data {
        #expect(endpoint == .withingsMeasures)
        let query = try #require(URLComponents(string: "?" + String(decoding: body, as: UTF8.self))?.queryItems)
            .reduce(into: [String: String]()) { $0[$1.name] = $1.value }
        queries.append(query)
        guard statuses.isEmpty else {
            return try JSONSerialization.data(withJSONObject: ["status": statuses.removeFirst()])
        }
        let matching: [Group]
        if let since = query["lastupdate"].flatMap(TimeInterval.init) {
            #expect(query["startdate"] == nil && query["enddate"] == nil)
            matching = groups.filter { $0.modified.timeIntervalSince1970 > since }
        } else {
            let start = try #require(query["startdate"].flatMap(TimeInterval.init))
            let end = try #require(query["enddate"].flatMap(TimeInterval.init))
            #expect(query["offset"] == nil)
            matching = groups.filter { (start...end).contains($0.measured.timeIntervalSince1970) }
        }
        let offset = query["offset"].flatMap(Int.init) ?? 0
        let page = matching.dropFirst(offset).prefix(pageSize)
        let isLast = offset + page.count >= matching.count
        return try JSONSerialization.data(withJSONObject: [
            "status": 0,
            "body": [
                "updatetime": Int64(clock.timeIntervalSince1970),
                "timezone": "UTC",
                "more": isLast ? 0 : 1,
                "offset": isLast ? 0 : offset + page.count,
                "measuregrps": page.map(Self.json)
            ] as [String: Any]
        ])
    }
}


/// Two studies that share one connection to the synthetic account, driven at explicit times. Custody accepts no measurement
/// from the future, so the scenario runs through the past 40 days unless a test needs the present.
struct WithingsAccountFixture: Sendable {
    let prepared: ProviderIngestionFixture.Prepared
    let authorization: ProviderFixture.Authorization
    let account: WithingsAccount
    let worker: ProviderIngestionService
    let base: Date

    static func prepare(
        on app: Application,
        windows: [TimeInterval] = [-3600, -3600],
        hasAllHistory: Bool = false,
        pageSize: Int = 100,
        profile: CollectionObservationProfile = .bodyWeight,
        token: String = "getmeas:1",
        registrationTokens: Set<String> = [],
        otherSource: (profile: CollectionObservationProfile, token: String)? = nil,
        base: Date = Date().addingTimeInterval(-3_456_000)
    ) async throws -> Self {
        let authorization = ProviderFixture.Authorization()
        await authorization.setCredentialLifetime(864_000)
        let base = Date(timeIntervalSince1970: base.timeIntervalSince1970.rounded(.up))
        let prepared = try await ProviderIngestionFixture.prepare(
            on: app,
            authorization: authorization,
            profile: profile,
            sourceToken: token,
            registration: ProviderFixture.registration(sourceTokens: registrationTokens.union([token, otherSource?.token ?? token])),
            measurementStarts: windows.map { base.addingTimeInterval($0) },
            hasAllHistory: hasAllHistory,
            otherSource: otherSource
        )
        let account = WithingsAccount(pageSize: pageSize)
        return try .init(
            prepared: prepared,
            authorization: authorization,
            account: account,
            worker: worker(on: app, prepared: prepared, authorization: authorization, account: account),
            base: base
        )
    }

    private static func worker(
        on app: Application,
        prepared: ProviderIngestionFixture.Prepared,
        authorization: ProviderFixture.Authorization,
        account: WithingsAccount,
        validator: FHIRValidationClient = ClinicalEventBatchTests.validator()
    ) throws -> ProviderIngestionService {
        try ProviderIngestionFixture.worker(
            on: app,
            prepared: prepared,
            authorization: authorization,
            transport: .init { endpoint, body, _, _ in try await account.reply(endpoint: endpoint, body: body) },
            validator: validator
        )
    }

    /// The same account and connection served by another process or validator.
    func reopened(on app: Application, validator: FHIRValidationClient = ClinicalEventBatchTests.validator()) throws -> Self {
        try .init(
            prepared: prepared,
            authorization: authorization,
            account: account,
            worker: Self.worker(on: app, prepared: prepared, authorization: authorization, account: account, validator: validator),
            base: base
        )
    }

    func time(_ seconds: TimeInterval) -> Date { base.addingTimeInterval(seconds) }

    func collect(at seconds: TimeInterval) async throws -> Bool {
        await account.setClock(time(seconds))
        return try await worker.run(connectionID: prepared.connection.id, now: time(seconds))
    }

    func run(at seconds: TimeInterval) async throws {
        try #require(try await collect(at: seconds))
    }

    func status(on app: Application) async throws -> ProviderConnectionService.Status {
        let service = try ProviderFixture.service(on: app, authorization: authorization)
        let statuses = try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) { try await service.statuses() }
        return try #require(statuses.first { $0.id == prepared.connection.id })
    }

    /// Lets the lease of a stopped process expire at a scenario time.
    func expireLease(at seconds: TimeInterval, on app: Application) async throws {
        try await ProviderSQL.sql(app.db)
            .raw("UPDATE provider_checkpoints SET lease_until = \(bind: time(seconds)) WHERE lease_until IS NOT NULL")
            .run()
    }

    /// Ends enrollments without a withdrawal.
    func endEnrollments(on app: Application, studies: [Int] = [0, 1]) async throws {
        for study in studies {
            let enrollment = try #require(try await Enrollment.find(prepared.enrollmentIDs[study], on: app.db))
            enrollment.endsAt = Date()
            try await enrollment.save(on: app.db)
        }
    }

    func disconnect(on app: Application) async throws -> ProviderConnectionService.Status {
        let service = try ProviderFixture.service(on: app, authorization: authorization)
        return try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
            try await service.disconnect(id: prepared.connection.id)
        }
    }

    /// Links the same account again, after a refusal or a disconnection.
    func reconnect(on app: Application) async throws -> ProviderConnectionService.Status {
        let service = try ProviderFixture.service(on: app, authorization: authorization)
        return try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
            let intent = try await service.start(registrationID: prepared.connection.registrationID, redirectID: "native")
            return try await service.complete(id: intent.id, state: ProviderFixture.state(intent), code: "synthetic-again")
        }
    }

    func withdraw(_ study: Int, on app: Application) async throws {
        _ = try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
            try await app.grove[ParticipantEnrollmentService.self].withdraw(enrollmentId: prepared.enrollmentIDs[study])
        }
    }
}
