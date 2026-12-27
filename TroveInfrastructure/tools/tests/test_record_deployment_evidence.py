# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

"""The deployment evidence record: its format, what fills it and what it must not contain."""

import contextlib
import copy
import io
import json
from pathlib import Path
import sys
import tempfile
import unittest
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import record_deployment_evidence as evidence  # noqa: E402
import set_aws_revision  # noqa: E402

REVISION = "0123456789abcdef0123456789abcdef01234567"
# A run ID with as many digits as an account ID.
CANDIDATE = {"schemaVersion": 1, "sourceRevision": REVISION, "run": "123456789012", "attempt": "1", "validatorIdentity": "sha256:" + "c" * 64,
             "images": {component: {"repository": repository, "digest": "sha256:" + "a" * 64}
                        for component, repository in set_aws_revision.CANDIDATE.values()}}
TIME, DIGEST = "2026-01-02T03:04:05Z", "d" * 64
ENTRIES = {
    "region": {"value": "us-west-2", "checks": ["network"]},
    "backupPolicy": {"value": {"Database base backups": "Daily", "Retention": "No automatic deletion"}, "checks": ["backups", "archives"]},
    "operator": {"value": "Operator through the provisioning role", "attestedBy": "operator"},
    "decision": {"value": "go", "attestedBy": "owner"},
    "reviewDate": {"value": "2026-06-30", "planned": True},
}


class EvidenceRecordTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)

    def write(self, name, value):
        path = self.root / name
        path.write_text(value if isinstance(value, str) else json.dumps(value))
        return path

    def run_command(self, entries=ENTRIES, checks=None, environment="dev", candidate=CANDIDATE):
        lines = checks or [f"{TIME}\tFAILED\tnetwork\tregion\tnetwork.txt\t{'0' * 64}\t",
                           *(f"{TIME}\tOK\t{name}\tproof\t{name}.txt\t{DIGEST}\t" for name in ("digests", "network", "backups", "archives"))]
        output = self.root / "aws-dev.json"
        output.unlink(missing_ok=True)
        arguments = ["record", "--environment", environment, "--candidate", str(self.write("candidate.json", candidate)),
                     "--release-check", "digests", "--checks", str(self.write("index.tsv", "\n".join(lines) + "\n")),
                     "--entries", str(self.write("entries.json", entries)), "--output", str(output),
                     "--configuration", f"site configuration={self.write('site.json', {'account': '111122223333'})}"]
        for number, approvals in enumerate(([{"state": "approved", "user": {"login": "fixture-login"}, "environments": [{"name": "image-publication"}]}],
                                            [{"state": "approved", "user": {"login": "fixture-login"}, "environments": [{"name": "dev"}]}])):
            arguments += ["--approvals", str(self.write(f"approvals-{number}.json", approvals))]
        messages = io.StringIO()
        with mock.patch.object(sys, "argv", arguments), contextlib.redirect_stderr(messages), contextlib.redirect_stdout(messages):
            status = evidence.main()
        self.assertEqual(output.exists(), status == 0)
        return (json.loads(output.read_text()) if status == 0 else None), messages.getvalue()

    def test_the_generator_fills_the_record_from_the_checks(self):
        record, message = self.run_command()
        self.assertIsNotNone(record, message)
        entries = record["entries"]
        self.assertEqual((record["schemaVersion"], record["environment"]), (1, "dev"))
        self.assertEqual(entries["release"]["status"], "verified")
        self.assertEqual(entries["release"]["value"]["commit"], REVISION)
        self.assertEqual({entries["release"]["value"][name] for name in set_aws_revision.CANDIDATE},
                         {f"{repository}@sha256:{'a' * 64}" for _, repository in set_aws_revision.CANDIDATE.values()})
        # The later result of a repeated check counts.
        self.assertEqual(entries["region"], {"status": "verified", "value": "us-west-2",
                                             "checks": [{"name": "network", "checkedAt": TIME, "sha256": DIGEST}]})
        self.assertEqual([check["name"] for check in entries["backupPolicy"]["checks"]], ["backups", "archives"])
        self.assertEqual(entries["approvals"]["value"], {"image-publication": "approved", "dev": "approved"})
        self.assertRegex(entries["configuration"]["value"]["site configuration"], "^sha256:[0-9a-f]{64}$")
        self.assertEqual({name: entries[name]["status"] for name in ("operator", "decision", "reviewDate", "pilotReport")},
                         {"operator": "attested", "decision": "attested", "reviewDate": "planned", "pilotReport": "unknown"})
        for value in ("fixture-login", "111122223333"):
            self.assertNotIn(value, json.dumps(record))
        self.assertIn("4 attested, 1 planned", message)

    def test_a_failed_or_missing_check_verifies_nothing(self):
        for result in ("FAILED", "CHECK", "MISSING"):
            _, message = self.run_command(checks=[f"{TIME}\tOK\t{name}\tproof\tfile\t{DIGEST}" for name in ("digests", "backups", "archives", "network")]
                                          + [f"{TIME}\t{result}\tbackups\tproof\tfile\t{DIGEST}"])
            self.assertIn(f"The check backups did not pass: {result}", message)
        _, message = self.run_command(checks=[f"{TIME}\tOK\tnetwork\tproof\tfile\t{DIGEST}"])
        self.assertIn("no result of the check digests", message)

    def test_entries_name_exactly_one_kind_of_support(self):
        for entry in ({"value": "x"}, {"value": "x", "checks": ["network"], "attestedBy": "operator"}, {"value": "x", "planned": False},
                      {"checks": ["network"]}, {"value": "x", "checks": []}, {"value": None, "attestedBy": "operator"},
                      {"value": "", "attestedBy": "operator"}, {"value": {}, "planned": True}, {"value": "x", "attestedBy": "operator", "note": "y"}):
            with self.subTest(entry=entry):
                self.assertIn("No record was written", self.run_command({**ENTRIES, "region": entry})[1])
        for name in ("release", "approvals", "configuration", "other"):
            with self.subTest(name=name):
                self.assertIn(f"must not contain {name}", self.run_command({**ENTRIES, name: {"value": "x", "attestedBy": "operator"}})[1])
        self.assertIn("The entry decision does not follow", self.run_command({**ENTRIES, "decision": {"value": "maybe", "attestedBy": "owner"}})[1])
        self.assertIn("The entry reviewDate does not follow", self.run_command({**ENTRIES, "reviewDate": {"value": "soon", "planned": True}})[1])
        self.assertIn("The record does not follow", self.run_command(environment="test")[1])

    def test_the_schema_defines_every_field_of_the_record(self):
        schema = json.loads(evidence.SCHEMA.read_text())
        entries = schema["properties"]["entries"]
        self.assertEqual(entries["required"], list(entries["properties"]))
        self.assertEqual(set(entries["properties"]), {
            "release", "configuration", "region", "storageTopology", "runtimeRoles", "providerRoutes", "backupPolicy", "auditRetention",
            "restoreTest", "ingestionRateLimit", "queueAgeLimit", "artifactBytesLimit", "exportConcurrencyLimit", "recoveryPointObjective",
            "recoveryTimeObjective", "accessRevocationDelay", "dataPolicy", "institutionalApproval", "schemaChangePolicyOwner", "operator",
            "approvals", "decision", "pilotReport", "reviewDate"})
        record, _ = self.run_command()
        for change in (lambda value: value.update(schemaVersion=2), lambda value: value.update(schemaVersion=True),
                       lambda value: value.update(note="x"), lambda value: value["entries"].pop("restoreTest"),
                       lambda value: value["entries"].update(other={"status": "unknown", "value": None}),
                       lambda value: value["entries"]["region"].pop("checks"), lambda value: value["entries"]["region"].update(status="planned"),
                       lambda value: value["entries"]["region"].update(status="passed"),
                       lambda value: value["entries"]["region"]["checks"][0].update(sha256="d"),
                       lambda value: value["entries"]["pilotReport"].update(value="x"),
                       lambda value: value["entries"]["operator"].pop("attestedBy")):
            changed = copy.deepcopy(record)
            change(changed)
            with self.assertRaises(evidence.Refused):
                evidence.check(changed)
        with self.assertRaisesRegex(KeyError, "maxProperties"):
            evidence.follows({}, {"maxProperties": 1}, schema)

    def test_identifiers_are_refused_without_repeating_them(self):
        for value, name in (("arn:aws:iam::111122223333:role/trove", "an ARN"), ("Account 111122223333", "an account ID"),
                            ("10.20.32.10/32", "an IPv4 address"), ("2001:db8:0:1:2:3:4:5", "an IPv6 address"), ("2001:db8::1", "an IPv6 address"),
                            ("operator@example.org", "an email address"), ("vpc-0a1b2c3d4e5f60718", "a resource ID"),
                            ("subnet-0a1b2c3d", "a resource ID"), ("AROAEXAMPLEEXAMPLE123", "a resource ID")):
            for entry in ({"value": value, "attestedBy": "operator"}, {"value": {value: "x"}, "attestedBy": "operator"},
                          {"value": "x", "attestedBy": value}):
                with self.subTest(value=value, entry=entry):
                    record, message = self.run_command({**ENTRIES, "operator": entry})
                    self.assertIsNone(record)
                    self.assertIn(f"contains {name}", message)
                    self.assertNotIn(value, message)
        # A field name is not repeated either, also when its value is refused.
        for entries in ({**ENTRIES, "operator": {"value": {"111122223333": "10.20.32.10"}, "attestedBy": "operator"}},
                        {**ENTRIES, "111122223333": {"value": "x", "attestedBy": "operator"}},
                        {**ENTRIES, "operator": {"value": "x", "checks": ["111122223333"]}}):
            with self.subTest(entries=entries):
                record, message = self.run_command(entries)
                self.assertIsNone(record)
                self.assertNotIn("111122223333", message)
        for run in ("arn:aws:iam::111122223333:role/trove", "10.20.32.10", "vpc-0a1b2c3d"):
            with self.subTest(run=run):
                record, message = self.run_command(candidate={**CANDIDATE, "run": run})
                self.assertIsNone(record)
                self.assertIn("record.entries.release.value", message)
                self.assertNotIn(run, message)
        for value in ("PostgreSQL 18.7 with TimescaleDB 2.32.3", "03:00 and 03:15 UTC", "aws-dev", "sha256:" + "1" * 64):
            with self.subTest(value=value):
                self.assertIsNotNone(self.run_command({**ENTRIES, "operator": {"value": value, "attestedBy": "operator"}})[0])

    def test_committed_records_follow_the_schema(self):
        for path in evidence.SCHEMA.parent.glob("aws-*.json"):
            with self.subTest(path=path.name):
                record = json.loads(path.read_text())
                evidence.check(record)
                self.assertEqual(path.name, f"aws-{record['environment']}.json")


if __name__ == "__main__":
    unittest.main()
