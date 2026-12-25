//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import FluentPostgresDriver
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
        try await sql.raw("GRANT UPDATE (state, bytes_sent, expires_at, token_expires_at) ON public.browser_export_transfers TO \(ident: role)").run()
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

    @Test
    func runtimeCannotInsertClinicalEventsForTaskSources() async throws {
        try await Self.withRuntime { fixture in
            try await DatabaseRuntimePrivileges.validate(on: fixture.database)
            let sql = try #require(fixture.database as? any SQLDatabase)
            let participant = try await ParticipantFixtures.createParticipant(on: fixture.database)
            let source = UUID()
            try await sql.raw("""
                INSERT INTO source_bindings (
                    id, participant_id, key_id, key_epoch, repository_kind, kind, identifier_root, event_identifier_system,
                    participant_identifier_system, participant_identifier_value, created_at
                ) VALUES (
                    \(bind: source), \(bind: participant.requireId()), \(bind: UUID()), '1',
                    'questionnaire-response', 'task-response-worker', 'urn:runtime-fixture:task', 'urn:runtime-fixture:task-event',
                    'urn:runtime-fixture:task-subject', 'synthetic', CURRENT_TIMESTAMP
                )
                """)
                .run()
            await #expect {
                try await sql.raw("""
                    INSERT INTO clinical_events (id, source_id, identifier_system, identifier_value, raw_bytes, raw_sha256,
                        validator_identity, target_intent, received_at, node_count)
                    VALUES (\(bind: UUID()), \(bind: source), 'urn:runtime-fixture:task-event', '1', \(bind: Data("synthetic".utf8)),
                        \(bind: String(repeating: "a", count: 64)), 'role-test', '[]', CURRENT_TIMESTAMP, 1)
                    """)
                    .run()
            } throws: { ($0 as? PSQLError)?.serverInfo?[.sqlState] == "23514" }
            let retained = try await sql.raw("SELECT id FROM clinical_events WHERE source_id = \(bind: source)").first()
            #expect(retained == nil)
        }
    }

    @Test
    func runtimeStartupRequiresTheAlwaysEnabledClinicalEventSourceGuard() async throws {
        try await Self.withRuntime { fixture in
            try await DatabaseRuntimePrivileges.validate(on: fixture.database)
            try await fixture.admin.raw("ALTER TABLE public.clinical_events DISABLE TRIGGER clinical_event_source_admission").run()
            await Self.expectRejected(on: fixture.database)
            try await fixture.admin.raw("ALTER TABLE public.clinical_events ENABLE ALWAYS TRIGGER clinical_event_source_admission").run()
            try await DatabaseRuntimePrivileges.validate(on: fixture.database)
            try await fixture.admin.raw("DROP TRIGGER clinical_event_source_admission ON public.clinical_events").run()
            await Self.expectRejected(on: fixture.database)
        }
    }
}
