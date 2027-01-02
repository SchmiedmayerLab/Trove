# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

"""Run the platform credential removal against a local stand-in for the AWS CLI."""

import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import textwrap
import unittest


SCRIPT = Path(__file__).resolve().parents[1] / "remove_aws_platform_credentials.py"
NAMESPACE = "trove-dev-inference-platform"
FIRST = f"{NAMESPACE}-0b6f1d4e-8c55-4f6a-9a51-2f6c1e0b3d42"
SECOND = f"{NAMESPACE}-6f0b1c55-8a67-4c50-9a5e-2f1c7e0b3d42"

# Keeps secrets as {name: "active" | "planned"} and records every invocation's arguments.
FAKE_AWS = textwrap.dedent("""\
    #!{python}
    import json, os, sys
    store_path, log_path = os.environ["FAKE_AWS_STORE"], os.environ["FAKE_AWS_LOG"]
    arguments = sys.argv[1:]
    with open(log_path, "a") as log:
        log.write(json.dumps(arguments) + "\\n")
    store = json.load(open(store_path))
    if "list-secrets" in arguments:
        prefix = arguments[arguments.index("--filters") + 1].removeprefix("Key=name,Values=")
        planned = "--include-planned-deletion" in arguments
        names = [name for name, state in sorted(store.items())
                 if prefix in name and (state == "active" or planned)]
        print(json.dumps({{"names": names, "next": None}}))
    elif "delete-secret" in arguments:
        name = arguments[arguments.index("--secret-id") + 1]
        if "--force-delete-without-recovery" in arguments:
            del store[name]
        else:
            store[name] = "planned"
        json.dump(store, open(store_path, "w"))
        print(json.dumps(name))
    else:
        sys.exit(2)
""")


class RemovePlatformCredentialsTests(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory(prefix="trove-platform-credentials-")
        root = Path(self.directory.name)
        (root / "bin").mkdir()
        fake = root / "bin" / "aws"
        fake.write_text(FAKE_AWS.format(python=sys.executable))
        fake.chmod(0o755)
        self.store = root / "store.json"
        self.log = root / "log.jsonl"
        self.log.write_text("")
        self.environment = {**os.environ, "PATH": f"{root / 'bin'}{os.pathsep}{os.environ['PATH']}",
                            "FAKE_AWS_STORE": str(self.store), "FAKE_AWS_LOG": str(self.log)}

    def tearDown(self):
        self.directory.cleanup()

    def run_script(self, store, window, namespace=NAMESPACE):
        self.store.write_text(json.dumps(store))
        return subprocess.run([sys.executable, "-B", str(SCRIPT), "--region", "us-west-2", "--namespace", namespace,
                               "--recovery-window-days", str(window)],
                              capture_output=True, text=True, env=self.environment, timeout=300)

    def calls(self):
        return [json.loads(line) for line in self.log.read_text().splitlines()]

    def test_dev_deletes_the_credentials_at_once_and_reports_none_left(self):
        others = {"inference-provider-key": "active", "trove-prod-inference-platform-" + FIRST[-36:]: "active"}
        result = self.run_script({FIRST: "active", SECOND: "active", **others}, 0)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(json.loads(self.store.read_text()), others)
        self.assertEqual(result.stdout.splitlines(), [f"{FIRST}: deleted", f"{SECOND}: deleted",
                                                      "No platform credentials remain."])
        deletions = [call for call in self.calls() if "delete-secret" in call]
        self.assertTrue(all("--force-delete-without-recovery" in call for call in deletions))
        # The leftover check also counts secrets scheduled for deletion.
        self.assertIn("--include-planned-deletion", self.calls()[-1])

    def test_dev_also_deletes_credentials_already_scheduled_for_deletion(self):
        result = self.run_script({FIRST: "planned", SECOND: "active"}, 0)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(json.loads(self.store.read_text()), {})
        self.assertEqual(result.stdout.splitlines(), [f"{FIRST}: deleted", f"{SECOND}: deleted", "No platform credentials remain."])

    def test_other_environments_leave_scheduled_credentials_to_their_window(self):
        result = self.run_script({FIRST: "planned", SECOND: "active"}, 7)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(json.loads(self.store.read_text()), {FIRST: "planned", SECOND: "planned"})
        deletions = [call for call in self.calls() if "delete-secret" in call]
        self.assertEqual([call[call.index("--secret-id") + 1] for call in deletions], [SECOND])

    def test_other_environments_keep_the_recovery_window(self):
        result = self.run_script({FIRST: "active"}, 7)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(json.loads(self.store.read_text()), {FIRST: "planned"})
        delete, = [call for call in self.calls() if "delete-secret" in call]
        self.assertEqual(delete[delete.index("--recovery-window-in-days") + 1], "7")
        self.assertNotIn("--force-delete-without-recovery", delete)

    def test_a_secret_with_the_prefix_that_is_no_credential_is_kept_and_reported(self):
        stray = f"{NAMESPACE}-notes"
        result = self.run_script({FIRST: "active", stray: "active"}, 0)
        self.assertEqual(result.returncode, 1)
        self.assertEqual(json.loads(self.store.read_text()), {stray: "active"})
        self.assertIn(f"{stray}: remains", result.stdout)

    def test_never_reads_a_value(self):
        self.run_script({FIRST: "active"}, 0)
        self.assertFalse(any("get-secret-value" in call for call in self.calls()))

    def test_refuses_other_namespaces_and_windows(self):
        for namespace, window in (("inference-provider-key", 0), ("trove-dev", 0), (NAMESPACE, 3), (NAMESPACE, 31)):
            with self.subTest(namespace=namespace, window=window):
                result = self.run_script({FIRST: "active"}, window, namespace)
                self.assertEqual(result.returncode, 2)
                self.assertEqual(json.loads(self.store.read_text()), {FIRST: "active"})


if __name__ == "__main__":
    unittest.main()
