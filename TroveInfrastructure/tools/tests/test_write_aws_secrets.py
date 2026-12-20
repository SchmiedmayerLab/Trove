# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

"""Run the secret writer against a local stand-in for the AWS CLI."""

import base64
import contextlib
import ctypes
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import textwrap
import unittest
from unittest.mock import Mock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import write_aws_secrets as writer

# Explicitly allow only the Python writer with a fake-only PATH, or the fake AWS executable.
REAL_RUN = subprocess.run
REAL_POPEN = subprocess.Popen

# Install the same deny-by-default guards inside the child writer process.
# Only the fixture AWS executable can be started, even if the writer changes.
FAKE_WRITER_RUNNER = """
import ctypes
import os
import runpy
import subprocess
import sys

def deny_framework(*args, **kwargs):
    raise AssertionError("Unexpected direct framework/Keychain lookup")

ctypes.CDLL = deny_framework
original_popen = subprocess.Popen

def fake_aws_only(arguments, *args, **kwargs):
    if not isinstance(arguments, (list, tuple)) or not arguments or arguments[0] != "aws" or kwargs.get("shell"):
        raise AssertionError("Unexpected child process in credential writer")
    return original_popen([os.environ["FAKE_AWS_EXECUTABLE"], *arguments[1:]], *args, **kwargs)

subprocess.Popen = fake_aws_only
sys.argv = sys.argv[1:]
runpy.run_path(sys.argv[0], run_name="__main__")
"""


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
    if "get-caller-identity" in arguments:
        print(json.dumps({{"Account": "123456789012", "Arn": "arn:aws:sts::123456789012:assumed-role/trove-dev-deployer/operator"}}))
        sys.exit(0)
    identifier = arguments[arguments.index("--secret-id") + 1]
    name = identifier.split(":secret:")[-1].removesuffix("-ABC123") if identifier.startswith("arn:") else identifier
    if name not in store:
        print("ResourceNotFoundException", file=sys.stderr)
        sys.exit(254)
    history = store.get("__history__", {{}}).get(name, [])
    if len(history) != len(store[name]):
        history = [{{"VersionId": str(index), "VersionStages": ["AWSCURRENT"] if index == len(store[name])-1 else []}}
                   for index, _ in enumerate(store[name])]
    if "describe-secret" in arguments and name == "tls-certificate":
        tags = store.get("__tags__", {{}}).get(name)
        print(json.dumps({{"ARN": "arn:aws:secretsmanager:us-west-2:123456789012:secret:tls-certificate-ABC123",
                          "Name": name, "Tags": [{{"Key": "managed-by", "Value": "external-secrets"}},
                          {{"Key": "Environment", "Value": "dev"}}, {{"Key": "Hostname", "Value": "dev.example.test"}}]
                          if tags == "Key=managed-by,Value=external-secrets" else None,
                          "DeletedDate": store.get("__deleted__", {{}}).get(name)}}))
    elif "describe-secret" in arguments:
        versions = {{item["VersionId"]: item["VersionStages"] for item in history}}
        if "--query" in arguments:
            print(json.dumps(versions or None))
        else:
            print(json.dumps({{"ARN": f"arn:aws:secretsmanager:us-west-2:123456789012:secret:{{name}}-ABC123",
                              "Name": name, "Tags": [{{"Key": "Project", "Value": "Trove"}},
                                                       {{"Key": "Environment", "Value": "dev"}}],
                              "VersionIdsToStages": versions}}))
    elif "list-secret-version-ids" in arguments:
        print(json.dumps({{"Versions": history}}))
    elif "put-secret-value" in arguments:
        assert arguments[arguments.index("--secret-string") + 1] == "file:///dev/stdin"
        token = arguments[arguments.index("--client-request-token") + 1] if "--client-request-token" in arguments else "new-" + str(len(history))
        value = sys.stdin.read()
        if token in [item["VersionId"] for item in history]:
            sys.exit(3)
        if "--version-stages" in arguments:
            stage = arguments[arguments.index("--version-stages") + 1]
            labels = [stage] + (["AWSCURRENT"] if not history else [])
        else:
            for item in history:
                item["VersionStages"] = ["AWSPREVIOUS"] if "AWSCURRENT" in item["VersionStages"] else []
            labels = ["AWSCURRENT"]
        history.append({{"VersionId": token, "VersionStages": labels}})
        store[name].append(value)
        store.setdefault("__history__", {{}})[name] = history
        json.dump(store, open(store_path, "w"))
        print(json.dumps(labels))
    elif "update-secret-version-stage" in arguments:
        label = arguments[arguments.index("--version-stage") + 1]
        if "--move-to-version-id" in arguments:
            assert not any(label in item["VersionStages"] for item in history)
            identifier = arguments[arguments.index("--move-to-version-id") + 1]
            next(item for item in history if item["VersionId"] == identifier)["VersionStages"].append(label)
        else:
            identifier = arguments[arguments.index("--remove-from-version-id") + 1]
            next(item for item in history if item["VersionId"] == identifier)["VersionStages"].remove(label)
        store.setdefault("__history__", {{}})[name] = history
        json.dump(store, open(store_path, "w"))
        print("{{}}")
    else:
        sys.exit(2)
""")


class WriteAwsSecretsTests(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory(prefix="trove-aws-secrets-")
        root = Path(self.directory.name)
        (root / "bin").mkdir()
        fake = root / "bin" / "aws"
        self.fake = fake
        fake.write_text(FAKE_AWS.format(python=sys.executable))
        fake.chmod(0o755)
        self.store = root / "store.json"
        self.log = root / "log.jsonl"
        self.store.write_text(json.dumps({name: [] for name in NAMES}))
        self.environment = {"PATH": str(root / "bin"), "AWS_CONFIG_FILE": os.devnull,
                            "AWS_SHARED_CREDENTIALS_FILE": os.devnull, "AWS_EC2_METADATA_DISABLED": "true",
                            "AWS_REGION": "us-west-2", "AWS_DEFAULT_REGION": "us-west-2",
                            "FAKE_AWS_STORE": str(self.store), "FAKE_AWS_LOG": str(self.log), "FAKE_AWS_EXECUTABLE": str(fake),
                            "TROVE_ENVIRONMENT": "dev"}
        for name in ("run", "call", "Popen"):
            guard = patch.object(subprocess, name, side_effect=AssertionError(f"Unexpected real {name}"))
            guard.start()
            self.addCleanup(guard.stop)
        guard = patch.object(ctypes, "CDLL", side_effect=AssertionError("Unexpected framework/Keychain access"))
        guard.start()
        self.addCleanup(guard.stop)

    def tearDown(self):
        self.directory.cleanup()

    def run_explicit_fake(self, arguments, *, stdin=None):
        self.assertIn(arguments[0], (sys.executable, str(self.fake)))
        if arguments[0] == sys.executable:
            self.assertEqual(arguments[1:5], ["-B", "-c", FAKE_WRITER_RUNNER, str(SCRIPT)])
        self.assertEqual(self.environment["PATH"], str(self.fake.parent))
        self.assertFalse({"AWS_ACCESS_KEY_ID", "AWS_SECRET_ACCESS_KEY", "AWS_SESSION_TOKEN", "AWS_PROFILE"} & self.environment.keys())
        with patch.object(subprocess, "Popen", REAL_POPEN):
            return REAL_RUN(arguments, input=stdin, capture_output=True, text=True, env=self.environment, timeout=60)

    def run_script(self, *arguments):
        return self.run_explicit_fake([sys.executable, "-B", "-c", FAKE_WRITER_RUNNER, str(SCRIPT), "--region", "us-west-2", *arguments])

    def initialize_generated(self):
        """Seed an isolated fake environment with the guarded writer function, not its standalone CLI."""
        store = json.loads(self.store.read_text())
        if "tls-certificate" not in store:
            store["tls-certificate"] = []
            store.setdefault("__tags__", {})["tls-certificate"] = "Key=managed-by,Value=external-secrets"
            self.store.write_text(json.dumps(store))
        def call(*args, stdin=None):
            result = self.run_explicit_fake([str(self.fake), *args], stdin=stdin)
            self.assertEqual(result.returncode, 0, result.stderr)
            return json.loads(result.stdout)
        for name in NAMES:
            snapshot = writer.inspect_secret(call, name, account="123456789012", region="us-west-2", environment="dev")
            writer.initialize_approved(call, name, snapshot, account="123456789012", region="us-west-2", environment="dev",
                                       before_generate=lambda *_: None, before_write=lambda *_: None)
        return subprocess.CompletedProcess([], 0, "\n".join(f"{name}: initialized" for name in NAMES) + "\n", "")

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
        result = self.initialize_generated()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.splitlines(), [f"{name}: initialized" for name in NAMES])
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

    def test_fabricated_inventory_has_no_standalone_cli(self):
        record = self.store.parent / "wrong-approval.json"
        record.write_text("{}")
        result = self.run_script("--approved-initialization", str(record), "--account", "123456789012",
                                 "--environment", "dev", "--require-registered-certificate")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("unrecognized arguments", result.stderr)
        self.assertEqual(self.values(), {name: [] for name in NAMES})
        self.assertFalse(self.log.exists())

    def test_rerun_keeps_every_value(self):
        self.assertEqual(self.initialize_generated().returncode, 0)
        before = self.values()
        result = self.run_script()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.splitlines(), [f"{name}: kept" for name in NAMES] + ["tls-certificate: kept"])
        self.assertEqual(self.values(), before)

    def test_operator_mode_requires_a_pre_registered_certificate_before_writing(self):
        result = self.run_script("--require-registered-certificate")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("registered certificate store is missing", result.stderr)
        self.assertEqual(self.values(), {name: [] for name in NAMES})
        self.assertEqual(self.certificate(), (None, None))
        store = {name: [] for name in NAMES}
        store["tls-certificate"] = []
        store["__tags__"] = {"tls-certificate": "Key=managed-by,Value=external-secrets"}
        self.store.write_text(json.dumps(store))
        result = self.run_script("--require-registered-certificate")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Missing keyrings require", result.stderr)
        self.assertEqual(self.values(), {name: [] for name in NAMES})
        result = self.initialize_generated()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.certificate(), ([], "Key=managed-by,Value=external-secrets"))

    def test_stored_certificate_is_kept_and_never_read(self):
        store = json.loads(self.store.read_text())
        store["tls-certificate"] = ["stored-certificate"]
        store["__tags__"] = {"tls-certificate": "Key=managed-by,Value=external-secrets"}
        self.store.write_text(json.dumps(store))
        result = self.initialize_generated()
        self.assertEqual(result.returncode, 0, result.stderr)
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
        self.assertEqual(self.initialize_generated().returncode, 0)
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
        self.assertEqual(self.initialize_generated().returncode, 0)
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
        self.assertEqual(self.initialize_generated().returncode, 0)
        before = self.values()
        for name in ("source-identity-keyring", "inference-keyring"):
            result = self.run_script("--replace", name)
            self.assertNotEqual(result.returncode, 0)
            self.assertEqual(self.values(), before)

    def run_with_input(self, value, *arguments):
        return self.run_explicit_fake([sys.executable, "-B", "-c", FAKE_WRITER_RUNNER, str(SCRIPT), "--region", "us-west-2", *arguments], stdin=value)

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
        self.assertEqual(self.initialize_generated().returncode, 0)
        for line in self.log.read_text().splitlines():
            arguments = json.loads(line)
            if "put-secret-value" in arguments:
                self.assertEqual(arguments[arguments.index("--secret-string") + 1], "file:///dev/stdin")


class VersionStore:
    """Metadata-only store with both AWS first-version label behaviors and an injected concurrent writer."""
    def __init__(self, auto_current=True, race=False):
        self.name = writer.KEYRING
        self.account = "123456789012"
        self.region = "us-west-2"
        self.environment = "dev"
        self.arn = f"arn:aws:secretsmanager:{self.region}:{self.account}:secret:{self.name}-ABC123"
        self.history = {}
        self.tags = [{"Key": "Project", "Value": "Trove"}, {"Key": "Environment", "Value": "dev"}]
        self.auto_current = auto_current
        self.race = race
        self.calls = []

    def call(self, service, operation, *arguments, stdin=None):
        self.calls.append((service, operation, *arguments))
        if operation == "describe-secret":
            return {"ARN": self.arn, "Name": self.name, "Tags": self.tags,
                    "VersionIdsToStages": {item: stages for item, stages in self.history.items() if stages}}
        if operation == "list-secret-version-ids":
            return {"Versions": [{"VersionId": version, "VersionStages": stages[:]} for version, stages in self.history.items()]}
        if operation == "put-secret-value":
            token = arguments[arguments.index("--client-request-token") + 1]
            stage = arguments[arguments.index("--version-stages") + 1]
            assert stdin is not None and token not in self.history
            if self.race:
                self.history["concurrent"] = ["AWSCURRENT"]
            self.history[token] = [stage] + (["AWSCURRENT"] if self.auto_current and not self.history else [])
            return {}
        if operation == "update-secret-version-stage":
            stage = arguments[arguments.index("--version-stage") + 1]
            if "--move-to-version-id" in arguments:
                assert not any(stage in values for values in self.history.values())
                token = arguments[arguments.index("--move-to-version-id") + 1]
                self.history[token].append(stage)
            else:
                token = arguments[arguments.index("--remove-from-version-id") + 1]
                self.history[token].remove(stage)
            return {}
        raise AssertionError(operation)

    def inspect(self):
        return writer.inspect_secret(self.call, self.name, account=self.account, region=self.region, environment=self.environment)

    def initialize(self, approved):
        writer.initialize_approved(self.call, self.name, approved, account=self.account, region=self.region,
                                   environment=self.environment,
                                   before_generate=lambda *args: self.calls.append(("guard", "reserve", *args[:1])),
                                   before_write=lambda *args: self.calls.append(("guard", "write-started", *args[:1])))


class ApprovedInitializationTests(unittest.TestCase):
    def setUp(self):
        for name in ("run", "call", "Popen"):
            guard = patch.object(subprocess, name, side_effect=AssertionError(f"Unexpected real {name}"))
            guard.start()
            self.addCleanup(guard.stop)
        guard = patch.object(ctypes, "CDLL", side_effect=AssertionError("Unexpected framework/Keychain access"))
        guard.start()
        self.addCleanup(guard.stop)

    def test_keyring_function_requires_custody_callbacks(self):
        store = VersionStore()
        approved = store.inspect()
        with self.assertRaisesRegex(ValueError, "reviewed custody guard"):
            writer.initialize_approved(store.call, store.name, approved, account=store.account, region=store.region,
                                       environment=store.environment)
        self.assertFalse(any(call[1] == "put-secret-value" for call in store.calls))

    def test_first_put_auto_current_or_explicit_promotion(self):
        for auto_current in (True, False):
            with self.subTest(auto_current=auto_current):
                store = VersionStore(auto_current=auto_current)
                approved = store.inspect()
                with patch.object(writer, "generate", return_value="synthetic"):
                    store.initialize(approved)
                final = store.inspect()
                self.assertIsNotNone(final["current"])
                self.assertEqual(final["versions"], {final["current"]: ["AWSCURRENT"]})
                writes = [call for call in store.calls if call[1] == "put-secret-value"]
                self.assertEqual(len(writes), 1)
                self.assertIn("--client-request-token", writes[0])
                self.assertIn("--version-stages", writes[0])
                self.assertEqual(any("--move-to-version-id" in call for call in store.calls), not auto_current)

    def test_concurrent_initialization_never_moves_other_current(self):
        store = VersionStore(race=True)
        approved = store.inspect()
        with patch.object(writer, "generate", return_value="synthetic"):
            with self.assertRaisesRegex(ValueError, "another credential version"):
                store.initialize(approved)
        self.assertEqual(store.history["concurrent"], ["AWSCURRENT"])
        self.assertFalse(any("--move-to-version-id" in call for call in store.calls))
        with self.assertRaisesRegex(ValueError, "history requires explicit recovery"):
            store.inspect()

    def test_approved_snapshot_or_tags_differ_before_any_write(self):
        store = VersionStore()
        approved = store.inspect()
        store.history["existing"] = ["AWSCURRENT"]
        with self.assertRaisesRegex(ValueError, "approved empty container changed"):
            store.initialize(approved)
        self.assertFalse(any(call[1] == "put-secret-value" for call in store.calls))
        store.tags[0]["Value"] = "Unrelated"
        with self.assertRaisesRegex(ValueError, "unexpected Project tag"):
            store.inspect()

    def test_external_pending_history_must_be_exactly_one_proven_setup_stage(self):
        store = VersionStore()
        options = dict(account=store.account, region=store.region, environment=store.environment, allow_pending=True)
        for history in ({"old": []}, {"old": ["AWSPREVIOUS"]}, {"old": [writer.SETUP_STAGE + "different"]},
                        {"old": [], "other": [writer.SETUP_STAGE + "other"]}):
            store.history = history
            with self.subTest(history=history), self.assertRaisesRegex(ValueError, "history|staging"):
                writer.inspect_secret(store.call, store.name, **options)
        store.history = {"known": [writer.SETUP_STAGE + "known"]}
        self.assertEqual(writer.inspect_secret(store.call, store.name, **options)["current"], None)

    def test_unlabeled_and_previous_only_history_is_never_empty(self):
        for labels in ([], ["AWSPREVIOUS"], ["AWSCURRENT", "AWSPREVIOUS"]):
            with self.subTest(labels=labels):
                store = VersionStore()
                store.history["old"] = labels
                with self.assertRaisesRegex(ValueError, "history"):
                    store.inspect()
                self.assertFalse(any(call[1] == "put-secret-value" for call in store.calls))


if __name__ == "__main__":
    unittest.main()
