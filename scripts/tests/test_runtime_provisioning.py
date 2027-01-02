# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

import os
import re
from pathlib import Path
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "TroveInfrastructure/database-operator/grant-runtime.sh"


class RuntimeProvisioningTests(unittest.TestCase):
    def run_fixture(self, **changes):
        with tempfile.TemporaryDirectory(prefix="trove-runtime-grants-") as directory:
            temporary = Path(directory)
            calls = temporary / "calls"
            psql = temporary / "psql"
            psql.write_text("""#!/bin/bash
printf '%s\\n' "$*" >> "$CALL_LOG"
case "$*" in
  *--file*) exit "${SCHEMA_STATUS:-0}" ;;
  *'\\password'*)
    IFS= read -r first
    IFS= read -r second
    [[ "$first" == "$DATABASE_PASSWORD" && "$second" == "$DATABASE_PASSWORD" ]] || exit 21
    exit "${PASSWORD_STATUS:-0}" ;;
esac
""")
            psql.chmod(0o755)
            environment = {
                **os.environ, "PATH": f"{temporary}:{os.environ['PATH']}",
                "CALL_LOG": str(calls), "PGUSER": "trove_operator", "PGDATABASE": "synthetic",
                "PGPASSWORD": "synthetic-operator-only", "DATABASE_USERNAME": "trove_runtime",
                "DATABASE_PASSWORD": "synthetic-runtime-only", **changes,
            }
            result = subprocess.run(["bash", str(SCRIPT)], env=environment, capture_output=True, text=True)
            return result, calls.read_text() if calls.exists() else ""

    def test_password_is_only_sent_on_stdin_before_login_is_enabled(self):
        result, calls = self.run_fixture()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn("synthetic-runtime-only", calls + result.stdout + result.stderr)
        self.assertNotIn("synthetic-operator-only", calls + result.stdout + result.stderr)
        self.assertLess(calls.index("\\password"), calls.index("LOGIN"))

    def test_invalid_identity_and_line_break_password_stop_before_psql(self):
        for values in (
            {"DATABASE_USERNAME": "trove_operator"}, {"DATABASE_USERNAME": "bad;role"},
            {"DATABASE_USERNAME": "r" * 64}, {"DATABASE_PASSWORD": "synthetic-runtime\nsecret"},
            {"DATABASE_PASSWORD": "synthetic-operator-only"},
        ):
            with self.subTest(values=values):
                result, calls = self.run_fixture(**values)
                self.assertEqual(result.returncode, 1)
                self.assertEqual(calls, "")

    def test_schema_and_password_errors_never_enable_login(self):
        for stage in ("SCHEMA_STATUS", "PASSWORD_STATUS"):
            with self.subTest(stage=stage):
                result, calls = self.run_fixture(**{stage: "19"})
                self.assertEqual(result.returncode, 19)
                self.assertNotIn("LOGIN", calls)

    def test_compose_separates_credentials_and_orders_privilege_setup(self):
        compose = (ROOT / "TroveInfrastructure/docker/docker-compose.yml").read_text()
        server = compose.split("  server:\n", 1)[1].split("  server-migrate:\n", 1)[0]
        migration = compose.split("  server-migrate:\n", 1)[1].split("  server-grants:\n", 1)[0]
        grants = compose.split("  server-grants:\n", 1)[1].split("  web:\n", 1)[0]
        self.assertNotIn("DATABASE_OPERATOR_", server)
        self.assertIn("DATABASE_USERNAME: ${DATABASE_OPERATOR_USERNAME}", migration)
        self.assertIn("server-grants:\n        condition: service_completed_successfully", server)
        self.assertIn("server-migrate:\n        condition: service_completed_successfully", grants)
        self.assertNotIn("profiles:", migration)

    def test_sql_rejections_are_errors_not_successful_psql_quit(self):
        source = (SCRIPT.parent / "grant-runtime.sql").read_text()
        self.assertNotIn("\\quit", source)
        self.assertNotRegex(source, r"(?m)^\s*\\q(?=\s|$)")
        for condition, message in (
            ("missing_schema", "Initialize the database schema before granting runtime access"),
            ("unsafe_role", "Refusing to repurpose an owner, privileged, or member role as the application login"),
            ("reserved_finalization_role", "Finalization principals cannot be provisioned as general runtime logins"),
            ("exposed_routine", "A routine that the operator cannot revoke is executable by the application login"),
            ("finalization_installed", "The operator configuration does not match the task observation finalization schema"),
        ):
            with self.subTest(condition=condition):
                self.assertRegex(
                    source,
                    rf"\\if :{condition}\s+DO \$\$ BEGIN RAISE EXCEPTION '{message}'; END \$\$;\s+\\endif",
                )

    def test_runtime_grants_cover_exactly_the_clinical_custody_tables(self):
        migration = (ROOT / "TroveServer/Sources/TroveServer/Migrations/Postgres/CreateClinicalEvents.swift").read_text()
        inventory = migration.split("private static let tables = [", 1)[1].split("]", 1)[0]
        expected = set(re.findall(r'"([a-z_]+)"', inventory))
        source = (SCRIPT.parent / "grant-runtime.sql").read_text()
        clinical_grants = source.split("GRANT SELECT, INSERT ON public.clinical_events,", 1)[1].split("TO", 1)[0]
        actual = {"clinical_events", *re.findall(r"public\.([a-z_]+)", clinical_grants)}
        self.assertEqual(actual, expected)

    def test_recording_transfer_grants_match_append_only_evidence(self):
        migration = (ROOT / "TroveServer/Sources/TroveServer/Migrations/Postgres/CreateRecordingTransfers.swift").read_text()
        inventory = migration.split("static let tables = [", 1)[1].split("]", 1)[0]
        expected = set(re.findall(r'"([a-z_]+)"', inventory))
        source = (SCRIPT.parent / "grant-runtime.sql").read_text()
        grants = source.split("GRANT SELECT, INSERT ON public.recording_transfers,", 1)[1].split("TO", 1)[0]
        actual = {"recording_transfers", *re.findall(r"public\.([a-z_]+)", grants)}
        self.assertEqual(actual, expected)

    def test_language_approvals_admit_only_insertion_and_revocation(self):
        source = (SCRIPT.parent / "grant-runtime.sql").read_text()
        privileges = set()
        for statement in re.findall(r"^GRANT ([^;]+?)\s+TO\s+:\"runtime_name\";", source, re.MULTILINE | re.DOTALL):
            granted, tables = re.split(r"\s+ON\s+", statement, maxsplit=1)
            if re.search(r"public\.questionnaire_language_approvals\b", tables):
                privileges.add(" ".join(granted.split()))
        self.assertEqual(privileges, {"SELECT, INSERT", "UPDATE (revoked_at, revoked_by_issuer, revoked_by_subject)"})

    def test_team_and_study_grants_admit_only_named_updates(self):
        source = (SCRIPT.parent / "grant-runtime.sql").read_text()
        grants = {}
        for granted, relations in re.findall(
            r'^GRANT\s+([^;]+?)\s+ON\s+([^;]+?)\s+TO\s+:"runtime_name";', source, re.MULTILINE
        ):
            for table in re.findall(r"public\.(team_[a-z_]+|researcher_identities|study_grants|initial_teams)\b", relations):
                grants.setdefault(table, set()).add(" ".join(granted.split()))
        self.assertEqual(grants, {
            "team_memberships": {
                "SELECT, INSERT", "UPDATE (role, updated_at, version, removed_at, removed_by_issuer, removed_by_subject)",
            },
            "team_invitations": {
                "SELECT, INSERT",
                "UPDATE (revoked_at, revoked_by_issuer, revoked_by_subject, accepted_at, accepted_issuer, accepted_subject, membership_id)",
            },
            "researcher_identities": {
                "SELECT, INSERT, DELETE", "UPDATE (identity_kind, identity, email, display_name, last_seen_at)",
            },
            "study_grants": {"SELECT, INSERT", "UPDATE (revoked_at, revoked_by_issuer, revoked_by_subject)"},
            "initial_teams": {"SELECT, INSERT"},
        })

    def test_every_routine_is_revoked_before_the_first_execute_grant(self):
        source = (SCRIPT.parent / "grant-runtime.sql").read_text()
        revoke = "SELECT format('REVOKE ALL ON ROUTINE %s FROM PUBLIC, %I', routine.oid::regprocedure, :'runtime_name')"
        self.assertEqual(source.count(revoke), 1)
        refusal = source.index("\\if :exposed_routine")
        self.assertLess(source.index(revoke), refusal)
        self.assertLess(refusal, source.index("GRANT EXECUTE"))
        # The refusal looks for the routines that the revoke selects.
        selected = source[source.index("FROM pg_catalog.pg_proc routine", source.index(revoke)):].split("\\gexec", 1)[0]
        checked = source[:refusal].rsplit("SELECT 1 FROM pg_catalog.pg_proc routine", 1)[1].rsplit(") AS exposed_routine", 1)[0]
        self.assertEqual(selected.split()[3:], checked.split())

    def test_authoring_runtime_accepts_only_lifecycle_updates(self):
        source = (SCRIPT.parent / "grant-runtime.sql").read_text()
        privileges = set()
        for granted, relations in re.findall(
            r'^GRANT\s+([^;]+?)\s+ON\s+([^;]+?)\s+TO\s+:"runtime_name";', source, re.MULTILINE
        ):
            if re.search(r"public\.authoring_jobs\b", relations):
                privileges.add(" ".join(granted.split()))
        self.assertEqual(privileges, {
            "SELECT, INSERT",
            "UPDATE (status, source_bytes, passages, candidate, applied_revision, attempt, lease_until)",
        })

    def test_every_runtime_login_only_reads_the_database_generation(self):
        source = (SCRIPT.parent / "grant-runtime.sql").read_text()
        statements = [line for line in source.splitlines() if "public.database_generation" in line]
        self.assertEqual(statements, [
            "REVOKE ALL ON public.database_generation FROM PUBLIC;",
            'GRANT SELECT ON public.database_generation TO :"runtime_name";',
        ])
        # The grant precedes the branch between the serving and the cleanup login, so both receive it.
        self.assertLess(source.index(statements[1]), source.index("\n\\if :cleanup_mode\n"))

    def test_shared_integration_credential_grants_are_column_scoped(self):
        source = (SCRIPT.parent / "grant-runtime.sql").read_text()
        grants = {}
        for granted, relations in re.findall(
            r'^GRANT\s+([^;]+?)\s+ON\s+([^;]+?)\s+TO\s+:"runtime_name";', source, re.MULTILINE
        ):
            for table in re.findall(r"public\.(integration_[a-z_]+)\b", relations):
                grants.setdefault(table, set()).add(" ".join(granted.split()))
        self.assertEqual(grants, {
            "integration_credentials": {
                "SELECT", "INSERT (id, owner_group_id, adapter, target, target_revision, operation, label, creation_audit_id)",
                "UPDATE (revocation_audit_id)",
            },
            "integration_credential_versions": {
                "SELECT", "INSERT (id, credential_id, secret_resource, state, key_id, credential_mac)",
                "UPDATE (state, secret_version, secret_arn, activation_audit_id, retirement_audit_id)",
            },
            "integration_credential_assignments": {
                "SELECT", "INSERT (id, credential_id, group_id, grant_audit_id)", "UPDATE (revocation_audit_id)",
            },
        })

    def test_provider_grants_cover_every_provider_table_without_deletion(self):
        sources = ROOT / "TroveServer/Sources/TroveServer"
        schemas = [*sources.glob("Migrations/Postgres/*Provider*.swift"), sources / "Modules/Provider/ProviderWorkerSchema.swift"]
        expected = {table for path in schemas for table in re.findall(r'schema\("(provider_[a-z_]+)"\)', path.read_text())}
        append_only = set(re.findall(
            r'protect\(table: "(provider_[a-z_]+)"', "".join(path.read_text() for path in schemas)
        ))
        source = (SCRIPT.parent / "grant-runtime.sql").read_text()
        privileges = {}
        for statement in re.findall(r"^GRANT ([^;]+?) TO :\"runtime_name\";", source, re.MULTILINE | re.DOTALL):
            granted, tables = statement.split(" ON ", 1)
            for table in re.findall(r"public\.(provider_[a-z_]+)", tables):
                privileges.setdefault(table, set()).add(" ".join(granted.split()))
        self.assertEqual(set(privileges), expected)
        self.assertEqual(append_only, {"provider_global_scopes", "provider_query_coverage", "provider_conversion_instants"})
        self.assertEqual(privileges, {
            "provider_registrations": {"SELECT, INSERT, UPDATE"}, "provider_connections": {"SELECT, INSERT, UPDATE"},
            "provider_link_intents": {"SELECT, INSERT, UPDATE"}, "provider_checkpoints": {"SELECT, INSERT, UPDATE"},
            "provider_worker_states": {"SELECT, INSERT, UPDATE"},
            "provider_staged_records": {"SELECT, INSERT", "UPDATE (event_id)"},
            "provider_query_coverage": {"SELECT, INSERT"}, "provider_conversion_instants": {"SELECT, INSERT"},
            "provider_global_scopes": {"SELECT, INSERT"}, "provider_dispatch_budgets": {"SELECT, UPDATE"},
        })
        for table in append_only:
            self.assertEqual(privileges[table], {"SELECT, INSERT"})
        # Startup refuses a runtime login that could rewrite, delete or delegate append-only provider evidence.
        check = (sources / "Core/DatabaseRuntimePrivileges.swift").read_text()
        protected = re.search(r"c\.relname IN \(([^)]*)\)", check).group(1)
        protected_tables = re.findall(r"'([a-z_]+)'", protected)
        self.assertLessEqual(append_only, set(protected_tables))
        self.assertIn(f"(SELECT count(*) FROM protected_relations) = {len(set(protected_tables))}", check)
