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


struct ProviderCredentialRevocationTests {
    /// The tokens of a revoked registration are deleted with the revocation. A revocation that cannot do this does not happen.
    @Test(arguments: [false, true])
    func revokingARegistrationDeletesOnlyItsTokens(isAuditUnavailable: Bool) async throws {
        try await TestApp.withApp { app, _ in
            let authorization = ProviderFixture.Authorization()
            let prepared = try await ProviderIngestionFixture.prepare(on: app, authorization: authorization)
            let other = try await ProviderRetainedFixture.newConnection(on: app, authorization: authorization)
            let original = try await ProviderSQL.connection(prepared.connection.id, on: app.db)
            let approved = try await ProviderRegistrationStore.requireApproved(original.registrationID, on: app.db)
            let store = ProviderRegistrationStore(database: app.db)
            let audit = ClinicalEventStoreTests.researcher.auditContext
            if isAuditUnavailable {
                try await TestDatabase.rejectAuditInserts(on: app.db)
                await #expect(throws: (any Error).self) {
                    try await store.configure(approved.configuration, approved: false, audit: audit)
                }
                #expect(try await ProviderSQL.connection(original.id, on: app.db).credentialEnvelope != nil)
                _ = try await ProviderRegistrationStore.requireApproved(original.registrationID, on: app.db)
                return
            }
            for _ in 0..<2 { try await store.configure(approved.configuration, approved: false, audit: audit) }
            let revoked = try await ProviderSQL.connection(original.id, on: app.db)
            #expect(revoked.credentialEnvelope == nil && revoked.status == .reauthorizationRequired)
            #expect(revoked.sourceID == original.sourceID && revoked.accountPseudonym == original.accountPseudonym)
            #expect(revoked.accountEnvelope.ciphertext == original.accountEnvelope.ciphertext)
            #expect(try await ProviderSQL.connection(other.id, on: app.db).credentialEnvelope != nil)
            let audits = try await ProviderSQL.sql(app.db)
                .raw("SELECT id FROM audit_events WHERE action = 'provider.credential.retired'")
                .all()
            #expect(audits.count == 1)

            try await store.configure(approved.configuration, approved: true, audit: audit)
            #expect(try await ProviderSQL.connection(original.id, on: app.db).status == .reauthorizationRequired)
        }
    }
}
