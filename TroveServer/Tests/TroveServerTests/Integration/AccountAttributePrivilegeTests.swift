//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import FluentPostgresDriver
import SQLKit
import Testing
@testable import TroveServer
import Vapor


@Suite(.enabled(if: Environment.get("TROVE_TEST_POSTGRES_PORT") != nil, "Requires an isolated PostgreSQL test database"))
struct AccountAttributePrivilegeTests {
    @Test(arguments: [
        "DELETE FROM account_attribute_observations WHERE false", "TRUNCATE account_attribute_observations",
        "UPDATE account_attribute_observations SET value = value WHERE false", "DELETE FROM account_attribute_disclosures WHERE false",
        "UPDATE account_attribute_disclosures SET consent_id = consent_id WHERE false", "TRUNCATE account_attribute_disclosures",
        "UPDATE account_attribute_policy SET retention_us = NULL WHERE false", "DELETE FROM account_attribute_policy WHERE false"
    ])
    func runtimeCannotRewriteHistoryOrDisclosures(statement: String) async throws {
        try await DatabaseRuntimePrivilegesTests.withRuntime { fixture in
            let sql = try #require(fixture.database as? any SQLDatabase)
            await #expect {
                try await sql.raw(SQLQueryString(statement)).run()
            } throws: { ($0 as? PSQLError)?.serverInfo?[.sqlState] == "42501" }
        }
    }

    @Test
    func runtimeCanSweepThroughTheExpiryView() async throws {
        try await DatabaseRuntimePrivilegesTests.withRuntime { fixture in
            let sql = try #require(fixture.database as? any SQLDatabase)
            #expect(try await AccountAttributeStore.retention(on: sql) == nil)
            try await sql.raw("DELETE FROM expired_account_attribute_observations").run()
            try await DatabaseRuntimePrivileges.validate(on: fixture.database)
        }
    }

    @Test(arguments: [
        "SELECT (receipt_id) ON public.account_attribute_disclosures",
        "INSERT (id) ON public.account_attribute_policy",
        "SELECT ON public.expired_account_attribute_observations",
        "DELETE ON public.account_attribute_observations"
    ])
    func startupRejectsBroaderAttributeGrants(grant: String) async throws {
        try await DatabaseRuntimePrivilegesTests.withRuntime { fixture in
            try await fixture.admin.raw("GRANT \(unsafeRaw: grant) TO \(ident: fixture.role)").run()
            await #expect(throws: Abort.self) {
                try await DatabaseRuntimePrivileges.validate(on: fixture.database)
            }
        }
    }

    @Test(arguments: [false, true], ["trove_check_account_attribute_disclosure", "trove_guard_disclosed_observation_id"])
    func startupRefusesExecutableCustodyGuards(cleanup: Bool, helper: String) async throws {
        let mode: DatabaseRuntimePrivileges.Mode = cleanup ? .cleanup : .serving
        try await DatabaseRuntimePrivilegesTests.withRuntime(mode: mode) { fixture in
            try await DatabaseRuntimePrivileges.validate(on: fixture.database, mode: mode)
            try await fixture.admin.raw("GRANT EXECUTE ON FUNCTION public.\(ident: helper)() TO \(ident: fixture.role)").run()
            await DatabaseRuntimePrivilegesTests.expectRejected(on: fixture.database, mode: mode)
        }
    }

    @Test
    func startupRequiresServingExpiryGrant() async throws {
        try await DatabaseRuntimePrivilegesTests.withRuntime { fixture in
            try await fixture.admin.raw("REVOKE DELETE ON public.expired_account_attribute_observations FROM \(ident: fixture.role)").run()
            await #expect(throws: Abort.self) {
                try await DatabaseRuntimePrivileges.validate(on: fixture.database)
            }
        }
    }
}
