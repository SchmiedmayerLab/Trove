//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import SQLKit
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

    /// The grants of `grant-runtime.sql` for study lifecycles, task receipts, omissions, reminders and account attributes.
    static func grantStudyExecution(role: String, on sql: any SQLDatabase) async throws {
        try await sql.raw("GRANT SELECT, INSERT, UPDATE, DELETE ON public.notification_devices TO \(ident: role)").run()
        try await sql.raw("GRANT SELECT, INSERT, UPDATE ON public.study_lifecycles TO \(ident: role)").run()
        try await sql.raw("""
            GRANT SELECT, INSERT ON public.study_lifecycle_transitions,
                public.task_sessions, public.task_completions, public.task_failures, public.task_excusals,
                public.collection_omissions, public.collection_omission_reasons, public.collection_omission_targets
                TO \(ident: role)
            """)
            .run()
        try await sql.raw("REVOKE ALL ON FUNCTION public.trove_check_omission_admission_order() FROM PUBLIC, \(ident: role)").run()
        try await AccountAttributeTests.grantRuntime(role: role, on: sql)
    }
}
