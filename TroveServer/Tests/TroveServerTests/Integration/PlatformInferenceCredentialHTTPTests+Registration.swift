// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import SQLKit
import Synchronization
import Testing
import TroveAPIServer
@testable import TroveServer


extension PlatformInferenceCredentialHTTPTests {
    @Test
    func registrationRejectsAnOperatorWhoseLiveRoleChangesAfterAdmission() async throws {
        let lookups = Mutex(0)
        try await Self.withRuntime(operatorEnabled: {
            lookups.withLock { count in
                count += 1
                return count == 1
            }
        }) { app, token, _, _, sends in
            let paths = Paths()
            let request = Components.Schemas.PlatformInferenceCredentialRegistrationInput(route: Self.route, label: "Shared fixture")
            try await Self.put(request, path: paths.credential, token: token, on: app, expecting: .forbidden)

            let sql = try #require(app.db as? any SQLDatabase)
            #expect(lookups.withLock { $0 } == 2)
            #expect(try await sql.raw("SELECT id FROM integration_credentials WHERE id = \(bind: paths.credentialID)").all().isEmpty)
            #expect(try await sql.raw("SELECT id FROM audit_events WHERE target_id = \(bind: paths.credentialID)").all().isEmpty)
            #expect(sends.count.withLock { $0 } == 0)
        }
    }

    @Test
    func concurrentIdenticalRegistrationReturnsSuccessTwiceWithOneAudit() async throws {
        try await Self.withRuntime { app, token, _, _, sends in
            let paths = Paths()
            let request = Components.Schemas.PlatformInferenceCredentialRegistrationInput(route: Self.route, label: "Shared fixture")
            async let first: Void = Self.put(request, path: paths.credential, token: token, on: app)
            async let second: Void = Self.put(request, path: paths.credential, token: token, on: app)
            _ = try await (first, second)

            let sql = try #require(app.db as? any SQLDatabase)
            #expect(try await sql.raw("""
                SELECT id FROM integration_credentials WHERE id = \(bind: paths.credentialID)
                """)
                .all().count == 1)
            #expect(try await sql.raw("""
                SELECT id FROM audit_events WHERE target_id = \(bind: paths.credentialID)
                    AND action = \(bind: AuditEvent.Action.platformIntegrationCredentialCreated.rawValue)
                """)
                .all().count == 1)
            #expect(sends.count.withLock { $0 } == 0)
        }
    }
}
