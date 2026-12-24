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
import TroveAPIServer
@testable import TroveServer


extension AccountAttributeTests {
    /// Another replica accepted the consent with a clock that runs ahead of this server.
    @Test
    func disclosureWaitsForTheRecordedConsentTime() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            try await Self.acceptScope(fixture: fixture, on: app)
            let current = try #require(
                try await ConsentRepository(database: app.db).findConsentRecord(enrollmentId: fixture.enrollmentIDs[0], revision: 2)
            )
            let consent = try current.requireID()
            let accepted = try #require(current.createdAt)
            let sql = try #require(app.db as? any SQLDatabase)
            func disclosures() async throws -> Int { try await sql.raw("SELECT receipt_id FROM account_attribute_disclosures").all().count }

            try await ClinicalEventBatchTests.setAcceptance(Date().addingTimeInterval(60), consent: consent, on: app.db)
            await #expect {
                try await Self.discloseBloodType(fixture: fixture, app: app, as: Self.reader)
            } throws: { ServerError.isClockDeferral($0) }
            #expect(try await disclosures() == 0)

            try await ClinicalEventBatchTests.setAcceptance(accepted, consent: consent, on: app.db)
            #expect(try await Self.discloseBloodType(fixture: fixture, app: app, as: Self.reader).value == "2")
            #expect(try await disclosures() == 1)
        }
    }
}
