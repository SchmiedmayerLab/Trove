"""Offline checks for synthetic PostgreSQL recovery observations."""

# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

import unittest
from unittest.mock import Mock, patch

from verify_backup_restore import DATABASE_EVIDENCE, RestoreCheckpoint
from verify_paired_physical_restore import fixture_script
from verify_process_restart import Checkpoint


class DatabaseEvidenceTests(unittest.TestCase):
    def setUp(self):
        self.checkpoint = object.__new__(RestoreCheckpoint)
        self.checkpoint.name = "trove_restart_abcdef123456"
        self.checkpoint.system_id = "7712345678901234567"
        self.checkpoint.summary = {}
        self.checkpoint.database_identity = None
        self.rows = [
            f"{self.checkpoint.system_id}|{self.checkpoint.name}|16384|public|2200|2",
            "grants|4|" + "a" * 64,
            "memberships|0|" + "b" * 64,
            "roles|2|" + "c" * 64,
            "schema|12|" + "f" * 64,
            "table|accounts|2|" + "d" * 64,
            "table|change_log|0|" + "e" * 64,
        ]
        self.checkpoint.sql = Mock(return_value="\n".join(self.rows))

    def test_one_shared_transaction_and_separate_logical_comparison(self):
        self.assertEqual(self.checkpoint.table_digests(), {"accounts": "d" * 64, "change_log": "e" * 64})
        self.assertEqual(self.checkpoint.summary["databaseObservations"], [self.rows])
        self.checkpoint.sql.assert_called_once()
        sql = DATABASE_EVIDENCE.read_text()
        self.assertTrue(self.checkpoint.sql.call_args.args[0].endswith(sql))
        self.assertEqual(fixture_script().count(sql), 1)
        self.assertEqual(sql.count("BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;"), 1)
        self.assertTrue(sql.rstrip().endswith("COMMIT;"))
        self.assertLess(sql.index("identity_check"), sql.index("FROM pg_roles"))
        self.assertLess(sql.index("inventory_check"), sql.index(r"\gexec"))
        self.assertNotRegex(sql.lower(), r"pg_authid|rolpassword|pg_shadow|rolconfig|select \*")

    def test_fresh_cluster_preserves_schema_but_changed_schema_fails(self):
        source = self.checkpoint.table_digests()
        self.checkpoint.system_id = "7712345678901234568"
        self.checkpoint.database_identity = None
        replacement = self.rows.copy()
        replacement[0] = f"{self.checkpoint.system_id}|{self.checkpoint.name}|99999|public|99998|2"
        replacement[1] = "grants|3|" + "9" * 64
        self.checkpoint.sql.return_value = "\n".join(replacement)
        self.assertEqual(self.checkpoint.table_digests(), source)
        replacement[4] = "schema|12|" + "0" * 64
        self.checkpoint.sql.return_value = "\n".join(replacement)
        with self.assertRaisesRegex(RuntimeError, "Database schema changed"):
            self.checkpoint.table_digests()
        self.assertEqual(len(self.checkpoint.summary["databaseObservations"]), 2)

    def test_schema_inputs_and_physical_checks_share_the_observation(self):
        sql = DATABASE_EVIDENCE.read_text()
        script = fixture_script().replace(sql, "")
        for field in ("format_type", "relpersistence, reloptions", "pg_get_viewdef(oid, true)", "relkind NOT IN ('f','S')",
                      "pg_get_expr(d.adbin, d.adrelid, true)", "pg_get_expr(p.polqual, p.polrelid, true)",
                      "pg_get_expr(p.polwithcheck, p.polrelid, true)", "pg_get_constraintdef(c.oid, true)", "i.indisunique",
                      "i.indisvalid", "i.indisready", "pg_get_indexdef(i.indexrelid, 0, true)", "t.tgenabled",
                      "pg_get_triggerdef(t.oid, true)", "relforcerowsecurity", "pg_policy", "pg_get_functiondef"):
            self.assertIn(field, sql)
        for assertion in ("has_table_privilege", "pg_has_role", "rolbypassrls", "FROM public.change_log",
                          "FROM timescaledb_information.hypertables", "FROM public.measurements", "i.active = e.active"):
            self.assertIn(assertion, sql[sql.index("inventory_check"):sql.index("COMMIT;")])
            self.assertNotIn(assertion, script)
        self.assertIn("DISABLE TRIGGER immutable_history", script)
        self.assertIn("Disabled trigger went undetected", script)

    def test_wrong_endpoint_partial_duplicate_or_overflow_never_recorded(self):
        output = "\n".join(self.rows)
        for invalid in ("", output.replace(self.checkpoint.system_id, "7712345678901234568"),
                        output.replace(self.checkpoint.name, "realm"), output.replace("public", "other"),
                        output.replace("schema|12", "schema|0"), output.replace("schema|12", "schema|16384"),
                        output.replace("memberships", "roles"), output.replace("change_log", "accounts"),
                        output.replace("accounts|2", "accounts|100001"), output.replace("d" * 64, "bad"),
                        "\n".join(self.rows[:-1]), output + "\nunexpected"):
            with self.subTest(invalid=invalid), self.assertRaises(RuntimeError):
                self.checkpoint.sql.return_value = invalid
                self.checkpoint.table_digests()
        self.assertEqual(self.checkpoint.summary, {})

    def test_recreated_source_database_or_schema_is_refused(self):
        self.checkpoint.table_digests()
        for oid in ("16384", "2200"):
            self.checkpoint.sql.return_value = "\n".join(self.rows).replace(oid, "99999")
            with self.assertRaisesRegex(RuntimeError, "identity changed"):
                self.checkpoint.table_digests()
        self.assertEqual(len(self.checkpoint.summary["databaseObservations"]), 1)

    def test_logical_replacement_requires_a_new_cluster(self):
        with patch.object(Checkpoint, "prepare_stores"):
            for system in ("", "123.45", self.checkpoint.system_id):
                self.checkpoint.sql.return_value = system
                with self.assertRaises(RuntimeError):
                    self.checkpoint.prepare_stores()
            self.checkpoint.sql.return_value = "7712345678901234568"
            self.checkpoint.prepare_stores()
            self.assertEqual(self.checkpoint.system_id, "7712345678901234568")
