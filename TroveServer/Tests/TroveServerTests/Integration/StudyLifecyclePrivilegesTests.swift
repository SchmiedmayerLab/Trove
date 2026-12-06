// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import SQLKit
import Testing
@testable import TroveServer
import Vapor


@Suite(.enabled(if: Environment.get("TROVE_TEST_POSTGRES_PORT") != nil, "Requires an isolated PostgreSQL test database"))
struct StudyLifecyclePrivilegesTests {
    /// The lifecycle grants of `grant-runtime.sql`.
    private static func grantLifecycle(_ fixture: DatabaseRuntimePrivilegesTests.RuntimeFixture) async throws {
        try await fixture.admin.raw("GRANT SELECT, INSERT, UPDATE ON public.study_lifecycles TO \(ident: fixture.role)").run()
        try await fixture.admin.raw("GRANT SELECT, INSERT ON public.study_lifecycle_transitions TO \(ident: fixture.role)").run()
    }

    @Test
    func productionLifecycleGrantsAreAccepted() async throws {
        try await DatabaseRuntimePrivilegesTests.withRuntime { fixture in
            try await Self.grantLifecycle(fixture)
            try await DatabaseRuntimePrivileges.validate(on: fixture.database)
            let sql = try #require(fixture.database as? any SQLDatabase)
            await #expect(throws: (any Error).self) { try await sql.raw("DELETE FROM study_lifecycle_transitions WHERE false").run() }
            await #expect(throws: (any Error).self) { try await sql.raw("UPDATE study_lifecycle_transitions SET id = id WHERE false").run() }
        }
    }

    @Test(arguments: [
        "UPDATE ON public.study_lifecycle_transitions", "UPDATE (reason) ON public.study_lifecycle_transitions",
        "DELETE ON public.study_lifecycle_transitions", "TRUNCATE ON public.study_lifecycle_transitions"
    ])
    func excessiveLifecyclePrivilegesAreRejected(grant: String) async throws {
        try await DatabaseRuntimePrivilegesTests.withRuntime { fixture in
            try await Self.grantLifecycle(fixture)
            try await fixture.admin.raw("GRANT \(unsafeRaw: grant) TO \(ident: fixture.role)").run()
            await #expect(throws: (any Error).self) { try await DatabaseRuntimePrivileges.validate(on: fixture.database) }
        }
    }
}
