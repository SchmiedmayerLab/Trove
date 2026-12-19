// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import FluentPostgresDriver
import Foundation
import SQLKit
import Testing
@testable import TroveServer
import Vapor


@Suite(.enabled(if: Environment.get("TROVE_TEST_POSTGRES_PORT") != nil, "Requires an isolated PostgreSQL test database"))
struct StudyExportPrivilegesTests {
    /// The export grants of `grant-runtime.sql`.
    static func grantRuntime(role: String, on sql: any SQLDatabase) async throws {
        try await sql.raw("""
            GRANT SELECT, INSERT ON public.study_export_jobs, public.study_export_files, public.study_export_file_members TO \(ident: role)
            """)
            .run()
        try await sql.raw("GRANT INSERT ON public.study_export_index_builds TO \(ident: role)").run()
        try await sql.raw("GRANT INSERT ON public.study_export_capture_builds TO \(ident: role)").run()
        try await sql.raw("GRANT SELECT, INSERT ON public.study_export_capture_members TO \(ident: role)").run()
        try await sql.raw("GRANT SELECT ON public.study_export_executions TO \(ident: role)").run()
        try await sql.raw("GRANT INSERT (id) ON public.study_export_executions TO \(ident: role)").run()
        try await sql.raw("GRANT SELECT, INSERT ON public.study_export_dispatch TO \(ident: role)").run()
        try await sql.raw("GRANT UPDATE (not_before, denied, dispatch_version) ON public.study_export_dispatch TO \(ident: role)").run()
        try await sql.raw("""
            GRANT EXECUTE ON FUNCTION public.trove_claim_study_export(uuid), public.trove_release_study_export(uuid, uuid),
                public.trove_renew_study_export(uuid, uuid), public.trove_lock_study_export_execution(uuid) TO \(ident: role)
            """)
            .run()
    }

    static func grantCleanup(role: String, on sql: any SQLDatabase) async throws {
        try await sql.raw("GRANT SELECT ON public.stored_artifacts TO \(ident: role)").run()
        try await sql.raw("GRANT UPDATE (state, cleanup_after, last_deleted_at) ON public.stored_artifacts TO \(ident: role)").run()
        try await sql.raw("""
            GRANT SELECT (artifact_id) ON public.enrollment_consents, public.published_studies, public.clinical_recording_attachments
                TO \(ident: role)
            """)
            .run()
        try await sql.raw("GRANT SELECT (response_artifact_id) ON public.task_completions TO \(ident: role)").run()
        try await sql.raw("GRANT INSERT ON public.audit_events TO \(ident: role)").run()
        try await sql.raw("""
            CREATE OR REPLACE FUNCTION public.trove_timescale_preloaded() RETURNS boolean
            LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog
            AS $$
                SELECT EXISTS (
                    SELECT 1 FROM unnest(string_to_array(current_setting('shared_preload_libraries'), ',')) AS library(name)
                    WHERE btrim(name) = 'timescaledb'
                )
            $$
            """)
            .run()
        try await sql.raw("REVOKE ALL ON FUNCTION public.trove_timescale_preloaded() FROM PUBLIC").run()
        try await sql.raw("GRANT EXECUTE ON FUNCTION public.trove_timescale_preloaded() TO \(ident: role)").run()
        try await sql.raw("GRANT SELECT (job_id, attempt_id, cleanup_after) ON public.study_export_attempts TO \(ident: role)").run()
        try await sql.raw("GRANT SELECT (id, attempt_id, lease_expires_at) ON public.study_export_executions TO \(ident: role)").run()
        try await sql.raw("GRANT SELECT (id, attempt_id) ON public.study_export_files TO \(ident: role)").run()
        try await sql.raw("GRANT EXECUTE ON FUNCTION public.trove_claim_study_export_cleanup(uuid, uuid) TO \(ident: role)").run()
        try await sql.raw("GRANT EXECUTE ON FUNCTION public.trove_finish_study_export_cleanup(uuid, uuid) TO \(ident: role)").run()
    }

    private static func verifyOmissionCapture(
        _ header: ExportMembership.Header, scope: ExportScope, expected: Int64, on sql: any SQLDatabase
    ) async throws {
        let store = StudyExportCaptureStore(sql: sql)
        let receipt = try await store.receipt(studyID: header.studyID, id: header.id)
        try await store.verifyOmissionEvidence(receipt, scope: scope)
        let row = try #require(try await sql.raw("""
            SELECT omission_evidence_rows FROM study_export_jobs WHERE id = \(bind: header.id)
            """)
            .first())
        #expect(try row.decode(column: "omission_evidence_rows", as: Int64.self) == expected)
    }

    @Test(arguments: [DatabaseRuntimePrivileges.Mode.serving, .cleanup])
    func exportRoleMatchesOnlyItsStartupMode(mode: DatabaseRuntimePrivileges.Mode) async throws {
        try await DatabaseRuntimePrivilegesTests.withRuntime(mode: mode) { fixture in
            try await DatabaseRuntimePrivileges.validate(on: fixture.database, mode: mode)
            await DatabaseRuntimePrivilegesTests.expectRejected(
                on: fixture.database, mode: mode == .cleanup ? .serving : .cleanup
            )
        }
    }

    @Test
    func cleanupLoginCanSweepOnlyTheRequestedNumberOfAttempts() async throws {
        try await DatabaseRuntimePrivilegesTests.withRuntime(mode: .cleanup) { fixture in
            try await DatabaseRuntimePrivileges.validate(on: fixture.database, mode: .cleanup)
            await DatabaseRuntimePrivilegesTests.expectRejected(on: fixture.database)
            let job = try await StudyExportExecutionTests.createJob(on: fixture.operatorDatabase, sql: fixture.admin)
            let execution = StudyExportExecution(sql: fixture.admin)
            let first = try #require(try await execution.claim(job))
            try await execution.release(first)
            let second = try #require(try await execution.claim(job))
            try await execution.release(second)
            let ready = try #require(try await execution.claim(job))
            try await StudyExportExecutionTests.sealEmpty(ready, on: fixture.operatorDatabase)

            var swept = Set<String>()
            for count in [1, 1, 0] {
                let result = try await StudyExportExecution.cleanup(on: fixture.database, limit: 1) { prefix in
                    #expect(swept.insert(prefix).inserted)
                }
                #expect(result.deleted == count)
                #expect(result.failed == 0)
            }
            let expected = [first, second].map {
                StudyExportArchiveStorage.Scope(jobID: $0.jobID, attemptID: $0.attemptID).prefix + "/"
            }
            #expect(swept == Set(expected))
        }
    }

    @Test
    func cleanupLoginRetiresSweptAttempts() async throws {
        try await DatabaseRuntimePrivilegesTests.withRuntime(mode: .cleanup) { fixture in
            try await DatabaseRuntimePrivileges.validate(on: fixture.database, mode: .cleanup)
            let attempt = try await StudyExportCleanupTests.abandonAttempt(on: fixture.operatorDatabase, sql: fixture.admin)
            let runtime = try #require(fixture.database as? any SQLDatabase)
            for (due, deleted) in [(false, 1), (false, 0), (true, 1), (true, 0)] {
                if due { try await StudyExportCleanupTests.makeDue(attempt, on: fixture.admin) }
                let result = try await StudyExportExecution.cleanup(on: fixture.database, limit: 100) { _ in }
                #expect((result.deleted, result.failed) == (deleted, 0))
            }
            let state = try await StudyExportCleanupTests.attemptState(attempt, on: fixture.admin)
            #expect(state.deleted && !state.queued)
            // The login can only move an attempt through the functions; it cannot change the queue directly.
            await #expect {
                try await runtime.raw("UPDATE study_export_attempts SET cleanup_after = NULL WHERE false").run()
            } throws: { ($0 as? PSQLError)?.serverInfo?[.sqlState] == "42501" }
        }
    }

    @Test
    func cleanupCannotAccessPrivateIndexOrCapture() async throws {
        try await DatabaseRuntimePrivilegesTests.withRuntime(mode: .cleanup) { fixture in
            let sql = try #require(fixture.database as? any SQLDatabase)
            for statement: SQLQueryString in [
                "SELECT member FROM study_export_file_members LIMIT 0",
                "SELECT job_id FROM study_export_index_builds LIMIT 0",
                "SELECT job_id FROM study_export_capture_builds LIMIT 0",
                "SELECT member FROM study_export_capture_members LIMIT 0",
                "INSERT INTO study_export_capture_builds (job_id) SELECT NULL::uuid WHERE false",
                """
                INSERT INTO study_export_capture_members (job_id, kind, ordinal, participant_id, enrollment_id, member)
                SELECT NULL::uuid, NULL::text, NULL::bigint, NULL::uuid, NULL::uuid, NULL::bytea WHERE false
                """,
                "INSERT INTO study_export_index_builds (job_id, attempt_id) SELECT NULL::uuid, NULL::uuid WHERE false",
                """
                INSERT INTO study_export_file_members (job_id, ordinal, member)
                SELECT NULL::uuid, NULL::bigint, NULL::bytea WHERE false
                """
            ] {
                await #expect {
                    try await sql.raw(statement).run()
                } throws: { ($0 as? PSQLError)?.serverInfo?[.sqlState] == "42501" }
            }
        }
    }

    @Test
    func productionExportGrantsEnforceLeaseAndImmutableFile() async throws {
        try await DatabaseRuntimePrivilegesTests.withRuntime { fixture in
            try await DatabaseRuntimePrivileges.validate(on: fixture.database)
            await DatabaseRuntimePrivilegesTests.expectRejected(on: fixture.database, mode: .cleanup)
            await #expect {
                _ = try await StudyExportExecution.cleanup(on: fixture.database, limit: 1) { _ in
                    Issue.record("Serving credentials must never schedule export deletion")
                }
            } throws: { ($0 as? PSQLError)?.serverInfo?[.sqlState] == "42501" }
            let sql = try #require(fixture.database as? any SQLDatabase)
            let job = try await StudyExportExecutionTests.createJob(on: fixture.database, sql: sql)
            let execution = StudyExportExecution(sql: sql)
            let failed = try #require(try await execution.claim(job))
            #expect(try await execution.renew(failed))
            try await execution.release(failed)
            let current = try #require(try await execution.claim(job))
            #expect(try await !execution.renew(failed))
            #expect(try await StudyExportExecutionTests.insertFile(job, attempt: failed.attemptID, on: sql) == nil)
            try await fixture.database.transaction { database in
                let transaction = try #require(database as? any SQLDatabase)
                try await StudyExportExecutionTests.insertBuild(current, on: transaction)
                try await StudyExportExecutionTests.insertMember(job, ordinal: 1, on: transaction)
                #expect(try await StudyExportExecutionTests.insertFile(job, attempt: current.attemptID, on: transaction, recordCount: 1) != nil)
            }
            #expect(try await StudyExportExecutionTests.memberOrdinals(job, on: sql) == [1])
            await #expect {
                try await StudyExportExecutionTests.insertMember(job, ordinal: 2, on: sql)
            } throws: { ($0 as? PSQLError)?.serverInfo?[.sqlState] == "23514" }
            #expect(try await execution.claim(job) == nil)
        }
    }

    @Test(arguments: [false, true])
    func runtimeSealsOmissionCapture(admitOmission: Bool) async throws {
        try await DatabaseRuntimePrivilegesTests.withRuntime { fixture in
            try await DatabaseRuntimePrivileges.validate(on: fixture.database)
            let app = fixture.operatorApp
            let enrollment = try await ClinicalEventStoreTests.prepare(on: app)
            let studyID = enrollment.studyIDs[0]
            if admitOmission {
                let omission = CollectionOmissionTests.omission(source: enrollment.source, consents: [enrollment.consentIDs[0]])
                let results = try await CollectionOmissionTests.submit([omission], fixture: enrollment, on: app)
                let receipt = try #require(results.first?.receipt)
                try #require(receipt.retainedConsentIds == omission.consentIds)
            }
            let expected: Int64 = admitOmission ? 1 : 0
            let scope = try ExportScope(nil)
            let header = ExportMembership.Header(
                studyID: studyID,
                id: UUID(),
                projectionSeed: UUID(),
                capturedAt: try TaskOccurrenceStore.microseconds(Date().addingTimeInterval(1)),
                versions: .current,
                scope: scope.value
            )
            try await fixture.database.transaction { database in
                let sql = try #require(database as? any SQLDatabase)
                let query = StudyDataQuery(database: database)
                let owners = try await query.lockCaptureOwners(studyID: studyID, scope: scope)
                _ = try await app.grove[StudyRepository.self].lockStudy(id: studyID, on: database)
                try await query.verifyCaptureOwners(owners, studyID: studyID, scope: scope)
                let store = StudyExportCaptureStore(sql: sql)
                var writer = try await store.begin(header)
                #expect(writer.omissionWatermark == expected)
                try await app.grove[StudyService.self].captureOmissionEvidence(scope: scope, owners: owners, sql: sql, writer: &writer)
                try await writer.seal(request: UUID())
            }
            let sql = try #require(fixture.database as? any SQLDatabase)
            try await Self.verifyOmissionCapture(header, scope: scope, expected: expected, on: sql)
        }
    }

    @Test
    func cleanupCannotAccessDispatch() async throws {
        try await DatabaseRuntimePrivilegesTests.withRuntime(mode: .cleanup) { fixture in
            let sql = try #require(fixture.database as? any SQLDatabase)
            for statement: SQLQueryString in [
                "SELECT * FROM study_export_dispatch LIMIT 0",
                "INSERT INTO study_export_dispatch DEFAULT VALUES",
                "UPDATE study_export_dispatch SET denied = true WHERE false",
                "UPDATE study_export_dispatch SET dispatch_version = 2 WHERE false",
                "SELECT public.trove_lock_study_export_execution(NULL::uuid)"
            ] {
                await #expect {
                    try await sql.raw(statement).run()
                } throws: { ($0 as? PSQLError)?.serverInfo?[.sqlState] == "42501" }
            }
        }
    }

    @Test(arguments: ["SELECT", "INSERT", "UPDATE (not_before)", "UPDATE (denied)", "UPDATE (dispatch_version)"])
    func missingRuntimeDispatchGrantsAreRejected(privilege: String) async throws {
        try await DatabaseRuntimePrivilegesTests.withRuntime { fixture in
            try await fixture.admin.raw("REVOKE \(unsafeRaw: privilege) ON public.study_export_dispatch FROM \(ident: fixture.role)").run()
            await DatabaseRuntimePrivilegesTests.expectRejected(on: fixture.database)
        }
    }

    @Test(arguments: ["SELECT (requester_issuer)", "INSERT (job_id)", "UPDATE (denied)", "UPDATE (dispatch_version)"])
    func cleanupDispatchGrantsAreRejected(privilege: String) async throws {
        try await DatabaseRuntimePrivilegesTests.withRuntime(mode: .cleanup) { fixture in
            try await fixture.admin.raw("GRANT \(unsafeRaw: privilege) ON public.study_export_dispatch TO \(ident: fixture.role)").run()
            await DatabaseRuntimePrivilegesTests.expectRejected(on: fixture.database, mode: .cleanup)
        }
    }
}

extension StudyExportPrivilegesTests {
    @Test(arguments: [
        "UPDATE study_export_jobs SET membership = membership WHERE false",
        "DELETE FROM study_export_jobs WHERE false",
        "UPDATE study_export_files SET content_descriptor = content_descriptor WHERE false",
        "DELETE FROM study_export_files WHERE false",
        "UPDATE study_export_file_members SET member = member WHERE false",
        "DELETE FROM study_export_file_members WHERE false",
        "TRUNCATE study_export_file_members",
        "SELECT job_id FROM study_export_index_builds WHERE false",
        "UPDATE study_export_index_builds SET attempt_id = NULL WHERE false",
        "DELETE FROM study_export_index_builds WHERE false",
        "TRUNCATE study_export_index_builds",
        "SELECT job_id FROM study_export_capture_builds WHERE false",
        "UPDATE study_export_capture_builds SET job_id = NULL WHERE false",
        "DELETE FROM study_export_capture_builds WHERE false",
        "TRUNCATE study_export_capture_builds",
        "UPDATE study_export_capture_members SET member = member WHERE false",
        "DELETE FROM study_export_capture_members WHERE false",
        "TRUNCATE study_export_capture_members",
        "UPDATE study_export_executions SET attempt_id = NULL, lease_expires_at = NULL WHERE false",
        "DELETE FROM study_export_executions WHERE false",
        "UPDATE public.collection_omissions SET id = id WHERE false",
        "DELETE FROM public.collection_omission_reasons WHERE false",
        "TRUNCATE public.collection_omission_targets",
        "SELECT public.trove_check_omission_admission_order()",
        "INSERT INTO study_export_executions (id, attempt_id, lease_expires_at) SELECT id, NULL, NULL FROM study_export_jobs WHERE false"
    ])
    func runtimeCannotWriteProtectedColumns(statement: String) async throws {
        try await DatabaseRuntimePrivilegesTests.withRuntime { fixture in
            let sql = try #require(fixture.database as? any SQLDatabase)
            await #expect {
                try await sql.raw(SQLQueryString(statement)).run()
            } throws: { ($0 as? PSQLError)?.serverInfo?[.sqlState] == "42501" }
        }
    }

    @Test(arguments: [
        "UPDATE ON public.study_export_jobs", "DELETE ON public.study_export_jobs", "TRUNCATE ON public.study_export_jobs",
        "UPDATE ON public.study_export_files", "DELETE ON public.study_export_files", "TRUNCATE ON public.study_export_files",
        "UPDATE (member) ON public.study_export_file_members", "DELETE ON public.study_export_file_members",
        "TRUNCATE ON public.study_export_file_members",
        "SELECT (job_id) ON public.study_export_index_builds", "UPDATE (attempt_id) ON public.study_export_index_builds",
        "SELECT (job_id) ON public.study_export_capture_builds", "UPDATE (job_id) ON public.study_export_capture_builds",
        "UPDATE (member) ON public.study_export_capture_members", "DELETE ON public.study_export_capture_members",
        "TRUNCATE ON public.study_export_capture_members", "EXECUTE ON FUNCTION public.trove_guard_study_export_capture()",
        "UPDATE ON public.study_export_executions", "UPDATE (attempt_id) ON public.study_export_executions",
        "INSERT ON public.study_export_executions", "INSERT (lease_expires_at) ON public.study_export_executions",
        "UPDATE ON public.collection_omissions", "DELETE ON public.collection_omission_reasons", "TRUNCATE ON public.collection_omission_targets",
        "EXECUTE ON FUNCTION public.trove_check_omission_admission_order()",
        "DELETE ON public.study_export_executions", "TRUNCATE ON public.study_export_executions",
        "UPDATE ON public.study_export_dispatch", "UPDATE (requester_subject) ON public.study_export_dispatch",
        "DELETE ON public.study_export_dispatch", "TRUNCATE ON public.study_export_dispatch",
        "SELECT ON public.study_export_attempts", "INSERT (attempt_id) ON public.study_export_attempts",
        "EXECUTE ON FUNCTION public.trove_claim_study_export_cleanup(uuid, uuid)",
        "EXECUTE ON FUNCTION public.trove_finish_study_export_cleanup(uuid, uuid)",
        "EXECUTE ON FUNCTION public.trove_guard_study_export_file()", "EXECUTE ON FUNCTION public.trove_guard_study_export_file_member()"
    ])
    func excessiveExportPrivilegesAreRejected(grant: String) async throws {
        try await DatabaseRuntimePrivilegesTests.withRuntime { fixture in
            try await fixture.admin.raw("GRANT \(unsafeRaw: grant) TO \(ident: fixture.role)").run()
            await DatabaseRuntimePrivilegesTests.expectRejected(on: fixture.database)
        }
    }

    @Test(arguments: ["SELECT (member)", "INSERT (ordinal)"])
    func cleanupMemberGrantsAreRejected(grant: String) async throws {
        try await DatabaseRuntimePrivilegesTests.withRuntime(mode: .cleanup) { fixture in
            try await fixture.admin.raw("GRANT \(unsafeRaw: grant) ON public.study_export_file_members TO \(ident: fixture.role)").run()
            await DatabaseRuntimePrivilegesTests.expectRejected(on: fixture.database, mode: .cleanup)
        }
    }

    @Test(arguments: ["SELECT", "INSERT"])
    func missingRuntimeMemberGrantsAreRejected(privilege: String) async throws {
        try await DatabaseRuntimePrivilegesTests.withRuntime { fixture in
            try await fixture.admin.raw("REVOKE \(unsafeRaw: privilege) ON public.study_export_file_members FROM \(ident: fixture.role)").run()
            await DatabaseRuntimePrivilegesTests.expectRejected(on: fixture.database)
        }
    }

    @Test
    func missingRuntimeIndexBuildGrantIsRejected() async throws {
        try await DatabaseRuntimePrivilegesTests.withRuntime { fixture in
            try await fixture.admin.raw("REVOKE INSERT ON public.study_export_index_builds FROM \(ident: fixture.role)").run()
            await DatabaseRuntimePrivilegesTests.expectRejected(on: fixture.database)
        }
    }

    @Test(arguments: [
        "INSERT ON public.study_export_capture_builds",
        "SELECT ON public.study_export_capture_members", "INSERT ON public.study_export_capture_members",
        "SELECT ON public.collection_omissions", "SELECT ON public.collection_omission_reasons", "SELECT ON public.collection_omission_targets",
        "INSERT ON public.collection_omissions", "INSERT ON public.collection_omission_reasons", "INSERT ON public.collection_omission_targets"
    ])
    func missingRuntimeCaptureGrantsAreRejected(grant: String) async throws {
        try await DatabaseRuntimePrivilegesTests.withRuntime { fixture in
            try await DatabaseRuntimePrivileges.validate(on: fixture.database)
            try await fixture.admin.raw("REVOKE \(unsafeRaw: grant) FROM \(ident: fixture.role)").run()
            await DatabaseRuntimePrivilegesTests.expectRejected(on: fixture.database)
        }
    }

    @Test(arguments: [
        "INSERT (job_id) ON public.study_export_capture_builds",
        "SELECT (member) ON public.study_export_capture_members", "INSERT (ordinal) ON public.study_export_capture_members",
        "SELECT ON public.collection_omissions", "INSERT ON public.collection_omissions",
        "SELECT (id) ON public.collection_omissions", "INSERT (id) ON public.collection_omissions",
        "SELECT ON public.collection_omission_reasons", "INSERT ON public.collection_omission_reasons",
        "SELECT (omission_id) ON public.collection_omission_reasons", "INSERT (omission_id) ON public.collection_omission_reasons",
        "SELECT ON public.collection_omission_targets", "INSERT ON public.collection_omission_targets",
        "SELECT (omission_id) ON public.collection_omission_targets", "INSERT (omission_id) ON public.collection_omission_targets",
        "EXECUTE ON FUNCTION public.trove_check_omission_admission_order()"
    ])
    func cleanupCaptureGrantsAreRejected(grant: String) async throws {
        try await DatabaseRuntimePrivilegesTests.withRuntime(mode: .cleanup) { fixture in
            try await DatabaseRuntimePrivileges.validate(on: fixture.database, mode: .cleanup)
            try await fixture.admin.raw("GRANT \(unsafeRaw: grant) TO \(ident: fixture.role)").run()
            await DatabaseRuntimePrivilegesTests.expectRejected(on: fixture.database, mode: .cleanup)
        }
    }

    @Test
    func runtimeCannotDelegateClaimPrivilege() async throws {
        try await DatabaseRuntimePrivilegesTests.withRuntime { fixture in
            try await fixture.admin.raw("""
                GRANT EXECUTE ON FUNCTION public.trove_claim_study_export(uuid) TO \(ident: fixture.role) WITH GRANT OPTION
                """)
                .run()
            await DatabaseRuntimePrivilegesTests.expectRejected(on: fixture.database)
        }
    }

    @Test
    func runtimeCannotDelegateDispatchUpdates() async throws {
        try await DatabaseRuntimePrivilegesTests.withRuntime { fixture in
            try await fixture.admin.raw("""
                GRANT UPDATE (dispatch_version) ON public.study_export_dispatch TO \(ident: fixture.role) WITH GRANT OPTION
                """)
                .run()
            await DatabaseRuntimePrivilegesTests.expectRejected(on: fixture.database)
        }
    }

    @Test
    func publicCannotInvokeLeaseFunctions() async throws {
        try await DatabaseRuntimePrivilegesTests.withRuntime { fixture in
            try await fixture.admin.raw("GRANT EXECUTE ON FUNCTION public.trove_claim_study_export(uuid) TO PUBLIC").run()
            await DatabaseRuntimePrivilegesTests.expectRejected(on: fixture.database)
        }
    }
}


extension StudyExportPrivilegesTests {
    @Test
    func runtimeCanInsertAndRescheduleDispatch() async throws {
        try await DatabaseRuntimePrivilegesTests.withRuntime { fixture in
            let sql = try #require(fixture.database as? any SQLDatabase)
            let job = try await StudyExportExecutionTests.createJob(on: fixture.database, sql: sql)
            try await StudyExportDispatchDatabaseTests.insert(job, on: sql)
            try await StudyExportDispatchDatabaseTests.expectReschedule(job, on: sql)
            try await StudyExportDispatchDatabaseTests.insert(
                try await StudyExportExecutionTests.createJob(on: fixture.database, sql: sql), on: sql, scheduled: .now
            )
            let dispatch = StudyExportDispatch(sql: sql)
            let candidate = try #require(try await dispatch.next())
            try await StudyExportDispatch.recordFailure(candidate, denied: true, on: fixture.database)
            #expect(try await dispatch.preparation(for: candidate.jobID) == .blocked)
            await #expect {
                try await StudyExportDispatchDatabaseTests.insert(UUID(), on: sql)
            } throws: { ($0 as? PSQLError)?.serverInfo?[.sqlState] == "23503" }
            for statement: SQLQueryString in [
                "UPDATE study_export_dispatch SET job_id = job_id WHERE false",
                "UPDATE study_export_dispatch SET requester_issuer = '' WHERE false",
                "UPDATE study_export_dispatch SET requester_subject = '' WHERE false",
                "UPDATE study_export_dispatch SET requester_client_id = NULL WHERE false",
                "DELETE FROM study_export_dispatch WHERE false",
                "TRUNCATE study_export_dispatch"
            ] {
                await #expect {
                    try await sql.raw(statement).run()
                } throws: { ($0 as? PSQLError)?.serverInfo?[.sqlState] == "42501" }
            }
        }
    }
    @Test(arguments: [
        "SELECT (attempt_id) ON public.study_export_attempts",
        "SELECT (lease_expires_at) ON public.study_export_executions",
        "SELECT (id) ON public.study_export_files",
        "EXECUTE ON FUNCTION public.trove_claim_study_export_cleanup(uuid, uuid)",
        "EXECUTE ON FUNCTION public.trove_finish_study_export_cleanup(uuid, uuid)"
    ])
    func missingCleanupExportGrantIsRejected(grant: String) async throws {
        try await DatabaseRuntimePrivilegesTests.withRuntime(mode: .cleanup) { fixture in
            try await fixture.admin.raw("REVOKE \(unsafeRaw: grant) FROM \(ident: fixture.role)").run()
            await DatabaseRuntimePrivilegesTests.expectRejected(on: fixture.database, mode: .cleanup)
        }
    }
}
