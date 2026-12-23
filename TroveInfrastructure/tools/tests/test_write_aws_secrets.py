# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

"""Run the secret writer against a local stand-in for the AWS CLI."""

import base64
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import textwrap
import unittest


SCRIPT = Path(__file__).resolve().parents[1] / "write_aws_secrets.py"
NAMES = (
    "server-db-credentials",
    "server-runtime-db-credentials",
    "server-cleanup-db-credentials",
    "keycloak-db-credentials",
    "keycloak-admin-credentials",
    "server-credentials",
    "source-identity-keyring",
    "inference-keyring",
)

# Keeps secrets in a JSON file and records every invocation's arguments.
FAKE_AWS = textwrap.dedent("""\
    #!{python}
    import json, os, sys
    store_path, log_path = os.environ["FAKE_AWS_STORE"], os.environ["FAKE_AWS_LOG"]
    arguments = sys.argv[1:]
    with open(log_path, "a") as log:
        log.write(json.dumps(arguments) + "\\n")
    store = json.load(open(store_path))
    if "create-secret" in arguments:
        name = arguments[arguments.index("--name") + 1]
        assert name not in store and "--secret-string" not in arguments
        store[name] = []
        store.setdefault("__tags__", {{}})[name] = arguments[arguments.index("--tags") + 1]
        json.dump(store, open(store_path, "w"))
        print(json.dumps(name))
        sys.exit(0)
    name = arguments[arguments.index("--secret-id") + 1]
    if name not in store:
        print("ResourceNotFoundException", file=sys.stderr)
        sys.exit(254)
    if "describe-secret" in arguments and name == "tls-certificate":
        tags = store.get("__tags__", {{}}).get(name)
        print(json.dumps({{"tags": [{{"Key": "managed-by", "Value": "external-secrets"}}] if tags == "Key=managed-by,Value=external-secrets" else None,
                          "deleted": store.get("__deleted__", {{}}).get(name)}}))
    elif "describe-secret" in arguments:
        versions = {{str(index): ["AWSCURRENT"] for index, _ in enumerate(store[name][-1:])}}
        print(json.dumps(versions or None))
    elif "put-secret-value" in arguments:
        assert arguments[arguments.index("--secret-string") + 1] == "file:///dev/stdin"
        store[name].append(sys.stdin.read())
        json.dump(store, open(store_path, "w"))
        print(json.dumps(["AWSCURRENT"]))
    else:
        sys.exit(2)
""")


class WriteAwsSecretsTests(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory(prefix="trove-aws-secrets-")
        root = Path(self.directory.name)
        (root / "bin").mkdir()
        fake = root / "bin" / "aws"
        fake.write_text(FAKE_AWS.format(python=sys.executable))
        fake.chmod(0o755)
        self.store = root / "store.json"
        self.log = root / "log.jsonl"
        self.store.write_text(json.dumps({name: [] for name in NAMES}))
        self.environment = {**os.environ, "PATH": f"{root / 'bin'}{os.pathsep}{os.environ['PATH']}",
                            "FAKE_AWS_STORE": str(self.store), "FAKE_AWS_LOG": str(self.log)}

    def tearDown(self):
        self.directory.cleanup()

    def run_script(self, *arguments):
        return subprocess.run([sys.executable, "-B", str(SCRIPT), "--region", "us-west-2", *arguments],
                              capture_output=True, text=True, env=self.environment, timeout=60)

    def values(self):
        store = json.loads(self.store.read_text())
        return {name: versions for name, versions in store.items() if not name.startswith("__") and name != "tls-certificate"}

    def certificate(self):
        store = json.loads(self.store.read_text())
        return store.get("tls-certificate"), store.get("__tags__", {}).get("tls-certificate")

    def assert_not_disclosed(self, result):
        values = [value for versions in self.values().values() for value in versions]
        disclosed = result.stdout + result.stderr + self.log.read_text()
        for value in values:
            for part in [value, *[str(item) for item in json.loads(value).values() if isinstance(item, str)]]:
                if part not in ("trove", "trove_runtime", "trove_cleanup", "keycloak", "admin"):
                    self.assertNotIn(part, disclosed)

    def test_first_run_writes_every_secret_in_the_documented_format(self):
        result = self.run_script()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.splitlines(),
                         [f"{name}: written" for name in NAMES] + ["tls-certificate: created without a value"])
        self.assertEqual(self.certificate(), ([], "Key=managed-by,Value=external-secrets"))
        current = {name: json.loads(versions[-1]) for name, versions in self.values().items()}
        self.assertEqual(current["server-db-credentials"]["username"], "trove")
        self.assertEqual(current["server-runtime-db-credentials"]["username"], "trove_runtime")
        self.assertEqual(current["server-cleanup-db-credentials"]["username"], "trove_cleanup")
        self.assertEqual(current["keycloak-db-credentials"]["username"], "keycloak")
        self.assertEqual(set(current["keycloak-admin-credentials"]), {"username", "password"})
        self.assertEqual(set(current["server-credentials"]), {"KEYCLOAK_CLIENT_SECRET"})
        logins = ("server-db-credentials", "server-runtime-db-credentials", "server-cleanup-db-credentials",
                  "keycloak-db-credentials", "keycloak-admin-credentials")
        passwords = [current[name]["password"] for name in logins] + [current["server-credentials"]["KEYCLOAK_CLIENT_SECRET"]]
        self.assertEqual(len(set(passwords)), 6)
        self.assertTrue(all(len(password) >= 40 for password in passwords))
        for name in ("source-identity-keyring", "inference-keyring"):
            keyring = current[name]
            self.assertEqual(keyring["version"], 1)
            self.assertEqual([key["id"] for key in keyring["keys"]], [keyring["currentKeyID"]])
            self.assertEqual(len(base64.b64decode(keyring["keys"][0]["keyBase64"], validate=True)), 32)
        self.assertNotEqual(current["source-identity-keyring"]["keys"], current["inference-keyring"]["keys"])
        self.assert_not_disclosed(result)

    def test_rerun_keeps_every_value(self):
        self.run_script()
        before = self.values()
        result = self.run_script()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.splitlines(), [f"{name}: kept" for name in NAMES] + ["tls-certificate: kept"])
        self.assertEqual(self.values(), before)

    def test_stored_certificate_is_kept_and_never_read(self):
        store = json.loads(self.store.read_text())
        store["tls-certificate"] = ["stored-certificate"]
        store["__tags__"] = {"tls-certificate": "Key=managed-by,Value=external-secrets"}
        self.store.write_text(json.dumps(store))
        result = self.run_script()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.splitlines()[-1], "tls-certificate: kept")
        self.assertEqual(self.certificate()[0], ["stored-certificate"])
        for line in self.log.read_text().splitlines():
            arguments = json.loads(line)
            if "tls-certificate" in arguments:
                self.assertTrue({"describe-secret"} & set(arguments) and "get-secret-value" not in arguments)

    def test_certificate_secret_that_external_secrets_cannot_use_stops_before_writing(self):
        for change in ({"__tags__": {"tls-certificate": "Key=other,Value=tag"}},
                       {"__tags__": {"tls-certificate": "Key=managed-by,Value=external-secrets"},
                        "__deleted__": {"tls-certificate": "2026-12-19T00:00:00Z"}}):
            with self.subTest(change=change):
                store = {name: [] for name in NAMES}
                store["tls-certificate"] = []
                store.update(change)
                self.store.write_text(json.dumps(store))
                result = self.run_script()
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("tls-certificate:", result.stderr)
                self.assertEqual(self.values(), {name: [] for name in NAMES})

    def test_rerun_writes_only_a_secret_without_value(self):
        self.run_script()
        store = json.loads(self.store.read_text())
        store["server-cleanup-db-credentials"] = []
        self.store.write_text(json.dumps(store))
        store = self.values()
        result = self.run_script()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.splitlines(), [
            f"{name}: {'written' if name == 'server-cleanup-db-credentials' else 'kept'}" for name in NAMES] + ["tls-certificate: kept"])
        after = self.values()
        self.assertEqual(json.loads(after["server-cleanup-db-credentials"][-1])["username"], "trove_cleanup")
        self.assertEqual({name: versions for name, versions in after.items() if name != "server-cleanup-db-credentials"},
                         {name: versions for name, versions in store.items() if name != "server-cleanup-db-credentials"})
        self.assert_not_disclosed(result)

    def test_replacing_a_named_secret_changes_only_that_secret(self):
        self.run_script()
        before = self.values()
        result = self.run_script("--replace", "server-credentials")
        self.assertEqual(result.returncode, 0, result.stderr)
        after = self.values()
        self.assertEqual(len(after["server-credentials"]), 2)
        self.assertNotEqual(after["server-credentials"][-1], before["server-credentials"][-1])
        self.assertEqual({name: versions for name, versions in after.items() if name != "server-credentials"},
                         {name: versions for name, versions in before.items() if name != "server-credentials"})
        self.assert_not_disclosed(result)

    def test_keyrings_are_never_replaced(self):
        self.run_script()
        before = self.values()
        for name in ("source-identity-keyring", "inference-keyring"):
            result = self.run_script("--replace", name)
            self.assertNotEqual(result.returncode, 0)
            self.assertEqual(self.values(), before)

    def run_with_input(self, value, *arguments):
        return subprocess.run([sys.executable, "-B", str(SCRIPT), "--region", "us-west-2", *arguments],
                              input=value, capture_output=True, text=True, env=self.environment, timeout=60)

    def test_provider_key_is_written_alone_from_standard_input(self):
        store = self.values()
        store["inference-provider-key"] = []
        self.store.write_text(json.dumps(store))
        result = self.run_with_input("sk-synthetic-provider-key\n", "--inference-provider-key")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.splitlines(), ["inference-provider-key: written"])
        after = self.values()
        self.assertEqual(after["inference-provider-key"], ["sk-synthetic-provider-key"])
        self.assertEqual({name: versions for name, versions in after.items() if name != "inference-provider-key"},
                         {name: [] for name in NAMES})
        self.assertNotIn("sk-synthetic-provider-key", result.stdout + result.stderr + self.log.read_text())
        for invalid in ("", "\n", "two words\n", "x" * 4097):
            refused = self.run_with_input(invalid, "--inference-provider-key")
            self.assertNotEqual(refused.returncode, 0)
            self.assertNotIn("two words", refused.stdout + refused.stderr)
        self.assertEqual(self.values()["inference-provider-key"], ["sk-synthetic-provider-key"])

    def test_missing_secret_stops_before_writing(self):
        store = self.values()
        del store["server-credentials"]
        self.store.write_text(json.dumps(store))
        result = self.run_script()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Apply the OpenTofu configuration first", result.stderr)
        self.assertEqual(self.values(), {name: [] for name in NAMES if name != "server-credentials"})

    def test_values_are_passed_on_standard_input_only(self):
        self.run_script()
        for line in self.log.read_text().splitlines():
            arguments = json.loads(line)
            if "put-secret-value" in arguments:
                self.assertEqual(arguments[arguments.index("--secret-string") + 1], "file:///dev/stdin")


if __name__ == "__main__":
    unittest.main()
