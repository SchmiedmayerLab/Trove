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
import Vapor


struct ProviderValidationLeaseTests {
    private actor LeaseLog {
        private(set) var remaining: [TimeInterval] = []

        func append(_ seconds: TimeInterval) { remaining.append(seconds) }
    }

    /// A page can hold thousands of records, and each is validated before the page is staged and again before it is accepted.
    @Test
    func validationKeepsAShortLease() async throws {
        try await TestApp.withApp { app, _ in
            let authorization = ProviderFixture.Authorization()
            let prepared = try await ProviderIngestionFixture.prepare(on: app, authorization: authorization)
            let upstream = ProviderIngestionFixture.Upstream(measuredAt: Date().addingTimeInterval(-30))
            let leases = LeaseLog()
            let database = app.db
            let shorten: @Sendable () async throws -> Void = {
                let soon = Date().addingTimeInterval(60)
                try await ProviderSQL.sql(database).raw("UPDATE provider_checkpoints SET lease_until = \(bind: soon) WHERE lease_id IS NOT NULL").run()
            }
            let worker = try ProviderIngestionFixture.worker(
                on: app,
                prepared: prepared,
                authorization: authorization,
                transport: .init { endpoint, _, bearer, _ in
                    try await shorten()
                    return try await upstream.reply(endpoint: endpoint, bearer: bearer)
                },
                validator: ClinicalEventBatchTests.validator {
                    let query: SQLQueryString = "SELECT lease_until FROM provider_checkpoints WHERE lease_id IS NOT NULL"
                    let row = try #require(try await ProviderSQL.sql(database).raw(query).first())
                    await leases.append(try row.decode(column: "lease_until", as: Date.self).timeIntervalSinceNow)
                    try await shorten()
                }
            )
            #expect(try await worker.run(connectionID: prepared.connection.id))
            let remaining = await leases.remaining
            #expect(remaining.count == 2)
            #expect(try #require(remaining.min()) > 120)
            #expect(try await ProviderSQL.sql(database).raw("SELECT id FROM clinical_events").all().count == 1)
        }
    }
}
