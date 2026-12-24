//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import PostgresNIO
import SQLKit
import Testing
@testable import TroveServer


extension DatabaseRuntimePrivilegesTests {
    static func grantAuthoringRuntime(role: String, on sql: any SQLDatabase) async throws {
        try await sql.raw("GRANT SELECT, INSERT ON public.authoring_jobs TO \(ident: role)").run()
        try await sql.raw("""
            GRANT UPDATE (status, source_bytes, passages, candidate, applied_revision, attempt, lease_until, revoked_at)
                ON public.authoring_jobs TO \(ident: role)
            """)
            .run()
    }

    @Test
    func authoringJobPrivilegesAllowLifecycleButProtectSourceIdentity() async throws {
        try await Self.withRuntime { fixture in
            try await DatabaseRuntimePrivileges.validate(on: fixture.database)
            let sql = try #require(fixture.database as? any SQLDatabase)
            let group = try await GroupFixtures.createGroup(on: fixture.operatorDatabase)
            let study = try await StudyFixtures.createStudy(on: fixture.operatorDatabase, groupId: group.requireId())
            let id = UUID()
            let source = Data("synthetic source".utf8)
            let digest = ArtifactStore.digest(source)
            try await sql.raw("""
                INSERT INTO authoring_jobs (id, study_id, owner_key, request_id, base_revision, format,
                    source_digest, source_bytes, work_until, status)
                VALUES (\(bind: id), \(bind: try study.requireId()), \(bind: String(repeating: "a", count: 64)),
                    \(bind: UUID()), \(bind: study.draftRevision), 'text', \(bind: digest), \(bind: source),
                    CURRENT_TIMESTAMP + INTERVAL '10 minutes', 'queued')
                """)
                .run()
            let replacement = Data("different source".utf8)
            await #expect {
                try await sql.raw("UPDATE authoring_jobs SET source_bytes = \(bind: replacement) WHERE id = \(bind: id)").run()
            } throws: { ($0 as? PSQLError)?.serverInfo?[.sqlState] == "23514" }
            let unchanged = try #require(try await AuthoringJobRecord.find(id, on: fixture.database))
            #expect(unchanged.source == source)
            #expect(unchanged.digest == digest)
            try await sql.raw("UPDATE authoring_jobs SET status = 'cancelled', source_bytes = NULL WHERE id = \(bind: id)").run()
            let cancelled = try #require(try await AuthoringJobRecord.find(id, on: fixture.database))
            #expect(cancelled.status == .cancelled)
            #expect(cancelled.source == nil)
            #expect(cancelled.digest == digest)
            await #expect {
                try await sql.raw("UPDATE authoring_jobs SET source_digest = source_digest WHERE false").run()
            } throws: { ($0 as? PSQLError)?.serverInfo?[.sqlState] == "42501" }
        }
    }

    @Test(arguments: [
        "UPDATE ON public.authoring_jobs",
        "UPDATE (owner_key) ON public.authoring_jobs",
        "DELETE ON public.authoring_jobs",
        "EXECUTE ON FUNCTION public.trove_guard_authoring_source()"
    ])
    func excessiveAuthoringPrivilegesAreRejected(grant: String) async throws {
        try await Self.withRuntime { fixture in
            try await DatabaseRuntimePrivileges.validate(on: fixture.database)
            try await fixture.admin.raw("GRANT \(unsafeRaw: grant) TO \(ident: fixture.role)").run()
            await Self.expectRejected(on: fixture.database)
        }
    }

    @Test(arguments: [
        "SELECT (source_bytes) ON public.authoring_jobs",
        "SELECT ON public.integration_credential_versions"
    ])
    func cleanupCannotReadHostedCustody(grant: String) async throws {
        try await Self.withRuntime(mode: .cleanup) { fixture in
            try await DatabaseRuntimePrivileges.validate(on: fixture.database, mode: .cleanup)
            try await fixture.admin.raw("GRANT \(unsafeRaw: grant) TO \(ident: fixture.role)").run()
            await Self.expectRejected(on: fixture.database, mode: .cleanup)
        }
    }

    @Test
    func forwardingAuthoringSourceReadPrivilegesIsRejected() async throws {
        try await Self.withRuntime { fixture in
            try await DatabaseRuntimePrivileges.validate(on: fixture.database)
            try await fixture.admin.raw("""
                GRANT SELECT (source_bytes) ON public.authoring_jobs TO \(ident: fixture.role) WITH GRANT OPTION
                """)
                .run()
            await Self.expectRejected(on: fixture.database)
        }
    }

    @Test(arguments: ["SELECT", "SELECT (source_bytes)"])
    func publicAuthoringSourceReadPrivilegesAreRejected(grant: String) async throws {
        try await Self.withRuntime { fixture in
            try await DatabaseRuntimePrivileges.validate(on: fixture.database)
            try await fixture.admin.raw("GRANT \(unsafeRaw: grant) ON public.authoring_jobs TO PUBLIC").run()
            await Self.expectRejected(on: fixture.database)
        }
    }

    @Test(arguments: ["DISABLE", "ENABLE REPLICA"])
    func startupRejectsAnInactiveAuthoringSourceGuard(mode: String) async throws {
        try await Self.withRuntime { fixture in
            try await DatabaseRuntimePrivileges.validate(on: fixture.database)
            try await fixture.admin.raw("""
                ALTER TABLE public.authoring_jobs \(unsafeRaw: mode) TRIGGER authoring_source_guard
                """)
                .run()
            await Self.expectRejected(on: fixture.database)
        }
    }

    @Test(arguments: [
        "SELECT ON public.authoring_jobs",
        "INSERT ON public.authoring_jobs",
        "UPDATE (lease_until) ON public.authoring_jobs",
        "UPDATE (revoked_at) ON public.authoring_jobs"
    ])
    func missingAuthoringPrivilegesAreRejected(grant: String) async throws {
        try await Self.withRuntime { fixture in
            try await DatabaseRuntimePrivileges.validate(on: fixture.database)
            try await fixture.admin.raw("REVOKE \(unsafeRaw: grant) FROM \(ident: fixture.role)").run()
            await Self.expectRejected(on: fixture.database)
        }
    }
}
