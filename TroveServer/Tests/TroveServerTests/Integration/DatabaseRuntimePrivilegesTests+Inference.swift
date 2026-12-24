// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import SQLKit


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
            GRANT INSERT (id, adapter, target, target_revision, operation, label, creation_audit_id)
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
}
