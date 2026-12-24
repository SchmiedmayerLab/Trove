// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import FluentPostgresDriver
import SQLKit
import Testing
@testable import TroveServer


extension DatabaseRuntimePrivilegesTests {
    static func grantInferenceRuntime(role: String, on sql: any SQLDatabase) async throws {
        let grants: [SQLQueryString] = [
            """
            GRANT SELECT ON public.inference_connections, public.inference_connection_approvals, public.inference_credential_versions
            TO \(ident: role)
            """,
            """
            GRANT INSERT (id, group_id, label, route_id, default_revision, default_grant_sequence)
            ON public.inference_connections TO \(ident: role)
            """,
            """
            GRANT INSERT (id, connection_id, route_generation, route_revision, purpose, evidence_sha256, valid_from, valid_until, principal_scope)
            ON public.inference_connection_approvals TO \(ident: role)
            """,
            """
            GRANT INSERT (id, connection_id, secret_resource, aws_secret_arn, state, created_at) ON public.inference_credential_versions TO \(ident: role)
            """,
            "GRANT UPDATE (disabled_at, platform_assignment_id, platform_version_id, credential_selection_audit_id) ON public.inference_connections TO \(ident: role)",
            "GRANT UPDATE (revoked_at) ON public.inference_connection_approvals TO \(ident: role)",
            """
            GRANT UPDATE (state, secret_version, aws_secret_version, aws_secret_arn, last_four, activation_audit_id) ON public.inference_credential_versions TO \(ident: role)
            """,
            "GRANT SELECT ON public.inference_credential_commands TO \(ident: role)",
            """
            GRANT INSERT (id, group_id, connection_id, operation, target_id, actor_issuer, actor_subject,
                request_id, revision_id, credential_selection_audit_id, key_id, credential_mac)
            ON public.inference_credential_commands TO \(ident: role)
            """,
            "GRANT UPDATE (receipt) ON public.inference_credential_commands TO \(ident: role)",
            "GRANT SELECT ON public.inference_route_registrations, public.inference_connection_check_attempts TO \(ident: role)",
            """
            GRANT INSERT (audit_id, credential_id, platform_assignment_id, platform_version_id, credential_selection_audit_id,
                route_id, route_generation, route_revision, evidence_sha256,
                upstream_allowance_id, reserved_at, reserved_input, reserved_output, settlement_digest)
            ON public.inference_connection_check_attempts TO \(ident: role)
            """,
            "GRANT UPDATE (settled_at, result, measured_input, measured_output, settlement_digest) ON public.inference_connection_check_attempts TO \(ident: role)",
            "GRANT SELECT ON public.hosted_authoring_attempts, public.hosted_authoring_allowance_limits TO \(ident: role)",
            """
            GRANT INSERT (audit_id, job_id, request_id, component_id, source_digest, passages_digest, questionnaire_digest,
                previous_review_digest, approval_id, credential_id, platform_assignment_id, platform_version_id, credential_selection_audit_id,
                route_id, route_generation,
                allowance_id, reserved_at, reserved_input, reserved_output, settlement_digest)
            ON public.hosted_authoring_attempts TO \(ident: role)
            """,
            "GRANT UPDATE (settled_at, outcome, measured_input, measured_output, settlement_digest) ON public.hosted_authoring_attempts TO \(ident: role)"
        ]
        for statement in grants + platformGrants(role: role) {
            try await sql.raw(statement).run()
        }
    }

    private static func platformGrants(role: String) -> [SQLQueryString] {
        [
            "GRANT SELECT ON public.inference_platform_default, public.inference_platform_default_eligibility TO \(ident: role)",
            "GRANT UPDATE (revision, route_id, route_generation, audit_id) ON public.inference_platform_default TO \(ident: role)",
            """
            GRANT INSERT (default_revision, group_id, sequence, eligible, audit_id)
            ON public.inference_platform_default_eligibility TO \(ident: role)
            """
        ]
    }

    static func grantIntegrationRuntime(role: String, on sql: any SQLDatabase) async throws {
        let grants: [SQLQueryString] = [
            """
            GRANT SELECT ON public.integration_credentials, public.integration_credential_versions, public.integration_credential_assignments
            TO \(ident: role)
            """,
            """
            GRANT INSERT (id, owner_group_id, adapter, target, target_revision, operation, label, creation_audit_id)
            ON public.integration_credentials TO \(ident: role)
            """,
            "GRANT UPDATE (revocation_audit_id) ON public.integration_credentials TO \(ident: role)",
            "GRANT INSERT (id, credential_id, secret_resource, state, key_id, credential_mac) ON public.integration_credential_versions TO \(ident: role)",
            """
            GRANT UPDATE (state, secret_version, secret_arn, activation_audit_id, retirement_audit_id)
            ON public.integration_credential_versions TO \(ident: role)
            """,
            "GRANT INSERT (id, credential_id, group_id, grant_audit_id) ON public.integration_credential_assignments TO \(ident: role)",
            "GRANT UPDATE (revocation_audit_id) ON public.integration_credential_assignments TO \(ident: role)"
        ]
        for statement in grants {
            try await sql.raw(statement).run()
        }
    }

    @Test(arguments: [
        "GRANT UPDATE (label) ON public.integration_credentials TO",
        "REVOKE SELECT ON public.integration_credential_assignments FROM",
        "REVOKE UPDATE (retirement_audit_id) ON public.integration_credential_versions FROM"
    ])
    func incorrectIntegrationCredentialPrivilegesAreRejected(change: String) async throws {
        try await Self.withRuntime { fixture in
            try await DatabaseRuntimePrivileges.validate(on: fixture.database)
            try await fixture.admin.raw("\(unsafeRaw: change) \(ident: fixture.role)").run()
            await Self.expectRejected(on: fixture.database)
        }
    }

    @Test(arguments: [
        ("inference_connections", "inference_connection_identity"),
        ("integration_credential_assignments", "integration_credential_transition"),
        ("integration_credential_versions", "integration_credential_rotation")
    ])
    func disabledInferenceCredentialGuardIsRejected(table: String, trigger: String) async throws {
        try await Self.withRuntime { fixture in
            try await DatabaseRuntimePrivileges.validate(on: fixture.database)
            try await fixture.admin.raw("""
                ALTER TABLE public.\(ident: table) DISABLE TRIGGER \(ident: trigger)
                """)
                .run()
            await Self.expectRejected(on: fixture.database)
        }
    }

    @Test(arguments: ["platform_assignment_id", "platform_version_id", "credential_selection_audit_id"])
    func missingInferenceSelectionColumnIsRejected(column: String) async throws {
        try await Self.withRuntime { fixture in
            try await DatabaseRuntimePrivileges.validate(on: fixture.database)
            try await fixture.admin.raw("""
                ALTER TABLE public.inference_connections RENAME COLUMN \(ident: column) TO displaced_selection_column
                """)
                .run()
            // Match the expected permissions for an unrelated column, so only the missing name rejects startup.
            try await fixture.admin.raw("""
                REVOKE UPDATE (displaced_selection_column) ON public.inference_connections FROM \(ident: fixture.role)
                """)
                .run()
            await Self.expectRejected(on: fixture.database)
        }
    }

    @Test(arguments: [
        "REVOKE UPDATE (platform_assignment_id) ON public.inference_connections FROM",
        "GRANT INSERT (platform_version_id) ON public.inference_connections TO",
        "REVOKE INSERT (aws_secret_arn) ON public.inference_credential_versions FROM",
        "REVOKE UPDATE (aws_secret_version) ON public.inference_credential_versions FROM",
        "GRANT INSERT (aws_secret_version) ON public.inference_credential_versions TO",
        "REVOKE INSERT (platform_assignment_id) ON public.hosted_authoring_attempts FROM",
        "REVOKE INSERT (platform_version_id) ON public.hosted_authoring_attempts FROM",
        "REVOKE INSERT (credential_selection_audit_id) ON public.hosted_authoring_attempts FROM",
        "GRANT UPDATE (credential_selection_audit_id) ON public.hosted_authoring_attempts TO"
    ])
    func incorrectInferencePrivilegesAreRejected(change: String) async throws {
        try await Self.withRuntime { fixture in
            try await DatabaseRuntimePrivileges.validate(on: fixture.database)
            try await fixture.admin.raw("\(unsafeRaw: change) \(ident: fixture.role)").run()
            await Self.expectRejected(on: fixture.database)
        }
    }

    @Test
    func runtimeCannotAcquireInferenceCredentialHistoryWrites() async throws {
        try await Self.withRuntime { fixture in
            let sql = try #require(fixture.database as? any SQLDatabase)
            try await sql.raw("UPDATE inference_connections SET disabled_at = CURRENT_TIMESTAMP WHERE false").run()
            try await sql.raw("UPDATE inference_credential_versions SET state = 'uncertain' WHERE false").run()
            try await sql.raw("UPDATE inference_credential_commands SET receipt = 'synthetic' WHERE false").run()
            await #expect {
                try await sql.raw("UPDATE inference_credential_commands SET credential_mac = credential_mac WHERE false").run()
            } throws: { ($0 as? PSQLError)?.serverInfo?[.sqlState] == "42501" }
            await #expect {
                try await sql.raw("UPDATE inference_credential_versions SET secret_resource = 'synthetic' WHERE false").run()
            } throws: { ($0 as? PSQLError)?.serverInfo?[.sqlState] == "42501" }
            await #expect {
                try await sql.raw("UPDATE inference_route_registrations SET upstream_allowance_id = 'forged' WHERE false").run()
            } throws: { ($0 as? PSQLError)?.serverInfo?[.sqlState] == "42501" }
            await #expect {
                try await sql.raw("UPDATE inference_connection_check_attempts SET upstream_allowance_id = 'forged' WHERE false").run()
            } throws: { ($0 as? PSQLError)?.serverInfo?[.sqlState] == "42501" }
            await #expect {
                try await sql.raw("DELETE FROM inference_credential_versions WHERE false").run()
            } throws: { ($0 as? PSQLError)?.serverInfo?[.sqlState] == "42501" }
            for denied: SQLQueryString in [
                "UPDATE hosted_authoring_allowance_limits SET daily_input = 1 WHERE false",
                "UPDATE hosted_authoring_attempts SET reserved_input = 1 WHERE false",
                "UPDATE inference_connection_check_attempts SET reserved_at = 1 WHERE false",
                "DELETE FROM hosted_authoring_attempts WHERE false",
                "UPDATE inference_connections SET default_revision = default_revision WHERE false",
                "UPDATE inference_platform_default SET singleton = singleton WHERE false",
                "UPDATE inference_platform_default_eligibility SET eligible = eligible WHERE false"
            ] {
                await #expect { try await sql.raw(denied).run() } throws: { ($0 as? PSQLError)?.serverInfo?[.sqlState] == "42501" }
            }
            try await fixture.admin.raw("""
                GRANT INSERT (secret_version) ON public.inference_credential_versions TO \(ident: fixture.role)
                """)
                .run()
            await Self.expectRejected(on: fixture.database)
        }
    }
}
