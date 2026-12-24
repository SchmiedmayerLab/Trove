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


extension DatabaseRuntimePrivilegesTests {
    static func withGroup(on fixture: RuntimeFixture, _ body: (String) async throws -> Void) async throws {
        let group = "trove_runtime_test_" + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        try await fixture.admin.raw("CREATE ROLE \(ident: group) NOLOGIN").run()
        do {
            try await body(group)
        } catch {
            try await removeRole(group, databaseName: fixture.databaseName, on: fixture.admin)
            throw error
        }
        try await removeRole(group, databaseName: fixture.databaseName, on: fixture.admin)
    }

    static func grantExportRuntime(_ role: String, on sql: any SQLDatabase) async throws {
        try await StudyExportPrivilegesTests.grantRuntime(role: role, on: sql)
        try await sql.raw("""
            GRANT SELECT, INSERT, DELETE ON public.browser_export_transfers, public.browser_export_session_fences TO \(ident: role)
            """)
            .run()
        try await sql.raw("GRANT UPDATE (state, bytes_sent, expires_at) ON public.browser_export_transfers TO \(ident: role)").run()
        try await sql.raw("GRANT UPDATE (closed, expires_at) ON public.browser_export_session_fences TO \(ident: role)").run()
    }
}


extension DatabaseRuntimePrivilegesTests {
    @Test(arguments: [
        "INSERT ON public.audit_events", "SELECT ON public.enrollment_consents", "INSERT ON public.task_completions",
        "INSERT ON public.study_lifecycle_transitions", "INSERT ON public.clinical_events", "SELECT ON public.recording_transfers",
        "INSERT ON public.provider_global_scopes", "UPDATE (withdrawn_at) ON public.enrollments",
        "UPDATE (revoked_at) ON public.source_installations", "UPDATE (invalidated_at) ON public.task_occurrences"
    ])
    func missingRequiredPrivilegesAreRejected(grant: String) async throws {
        try await Self.withRuntime { fixture in
            try await fixture.admin.raw("REVOKE \(unsafeRaw: grant) FROM \(ident: fixture.role)").run()
            await Self.expectRejected(on: fixture.database)
        }
    }
}
