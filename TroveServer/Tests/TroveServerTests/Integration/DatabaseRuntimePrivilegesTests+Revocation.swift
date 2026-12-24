// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import SQLKit
import Testing
@testable import TroveServer


extension DatabaseRuntimePrivilegesTests {
    @Test(arguments: [
        ("source_bindings", "source_bindings_insert_guard", "trove_guard_source_bindings_insert"),
        ("source_installations", "source_installations_insert_guard", "trove_guard_source_installations_insert"),
        ("source_installations", "source_installations_identity", "trove_protect_source_installations"),
        ("study_delegations", "study_delegation_insert_guard", "trove_guard_study_delegation_insert"),
        ("invitation_codes", "invitation_code_guard", "trove_guard_invitation_code"),
        ("enrollments", "enrollment_invitation_code", "trove_guard_enrollment_invitation_code")
    ])
    func runtimeRequiresEveryRevocationGuard(table: String, trigger: String, function: String) async throws {
        try await Self.withRuntime { fixture in
            try await DatabaseRuntimePrivileges.validate(on: fixture.database)
            try await fixture.admin.raw("ALTER TABLE public.\(ident: table) DISABLE TRIGGER \(ident: trigger)").run()
            await Self.expectRejected(on: fixture.database)
            try await fixture.admin.raw("ALTER TABLE public.\(ident: table) ENABLE ALWAYS TRIGGER \(ident: trigger)").run()
            try await DatabaseRuntimePrivileges.validate(on: fixture.database)
            try await fixture.admin.raw("GRANT EXECUTE ON FUNCTION public.\(ident: function)() TO \(ident: fixture.role)").run()
            await Self.expectRejected(on: fixture.database)
        }
    }
}
