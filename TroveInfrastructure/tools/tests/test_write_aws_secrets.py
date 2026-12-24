# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

"""Exercise the setup credential writer with synthetic in-memory AWS responses."""

import base64
import ctypes
import io
import json
import os
from pathlib import Path
import runpy
import subprocess
import sys
import unittest
from types import SimpleNamespace
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import setup_aws_environment as setup
import write_aws_secrets as writer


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


class VersionStore:
    """In-memory store with both AWS first-version label behaviors and an optional concurrent writer."""
    def __init__(self, auto_current=True, race=False, name=writer.KEYRING):
        self.name = name
        self.value = None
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
            self.value = stdin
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
        return writer.inspect_container(self.call, self.name, account=self.account, region=self.region, environment=self.environment)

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

    def test_no_standalone_access_even_with_old_writer_flags(self):
        for environment in (None, "dev", "tlsrehearsal"):
            env = {"TROVE_ENVIRONMENT": environment} if environment else {}
            for args in ([], ["--initialize-certificate"], ["--require-registered-certificate"],
                         ["--replace", "server-credentials"], ["--replace", "source-identity-keyring"],
                         ["--approved-initialization", "untrusted.json"], ["--inference-provider-key"]):
                with self.subTest(environment=environment, args=args), patch.dict(os.environ, env, clear=True):
                    argv = [str(SCRIPT), "--region", "us-west-2", "--environment", environment or "dev", *args]
                    with patch.object(sys, "argv", argv), patch.object(sys, "stdin", io.StringIO("synthetic")) as stream:
                        with self.assertRaisesRegex(SystemExit, "setup_aws_environment.py"):
                            runpy.run_path(str(SCRIPT), run_name="__main__")
                        self.assertEqual(stream.tell(), 0)

    def test_only_generated_credentials_can_be_initialized(self):
        self.assertEqual(writer.NAMES, NAMES)
        store = VersionStore()
        for name in ("tls-certificate", "inference-provider-key", "identity-provider-credentials", "directory-credentials"):
            with self.subTest(name=name), self.assertRaisesRegex(ValueError, "Only generated"):
                writer.initialize_approved(store.call, name, {}, account=store.account, region=store.region,
                                           environment=store.environment)
        self.assertEqual(store.calls, [])

    def test_scope_and_complete_history_are_required_before_generation(self):
        for attribute, value in (("account", "000000000000"), ("region", "us-east-1"), ("environment", "staging"),
                                 ("environment", ""), ("tags", [])):
            store = VersionStore()
            approved = store.inspect()
            setattr(store, attribute, value)
            with self.subTest(attribute=attribute, value=value), self.assertRaises(ValueError):
                store.initialize(approved)
            self.assertIsNone(store.value)
        store = VersionStore()
        store.tags.append({"Key": "Environment", "Value": "dev"})
        with self.assertRaisesRegex(ValueError, "Environment tag"):
            store.inspect()
        for response in ({}, {"Versions": [], "NextToken": "more"}, {"Versions": [], "ARN": "different"}):
            store = VersionStore()
            with patch.object(store, "call", side_effect=[store.call("secretsmanager", "describe-secret"), response]):
                with self.assertRaisesRegex(ValueError, "incomplete credential history"):
                    store.inspect()

    def test_retained_reference_cannot_read_another_account(self):
        store = VersionStore()
        with self.assertRaisesRegex(ValueError, "unexpected retained credential ARN"):
            writer.inspect_container(store.call, "identity-provider-client-secret", account=store.account,
                                  region=store.region, environment=store.environment,
                                  retained_arn="arn:aws:secretsmanager:us-west-2:000000000000:secret:identity-provider-client-secret-ABC123")
        self.assertFalse(store.calls)

    def test_setup_refuses_missing_or_mismatched_operator_scope_before_aws(self):
        site = SimpleNamespace(name="dev", region="us-west-2", account="123456789012")
        env = {"AWS_CONFIG_FILE": os.devnull, "AWS_SHARED_CREDENTIALS_FILE": os.devnull,
               "AWS_REGION": site.region, "AWS_DEFAULT_REGION": site.region,
               "AWS_SESSION_TOKEN": "synthetic", "TROVE_ENVIRONMENT": site.name}
        for key in env:
            with self.subTest(key=key), patch.dict(os.environ, {**env, key: ""}, clear=True):
                with self.assertRaisesRegex(setup.Stop, "provisioning operator wrapper"):
                    setup.Setup(site, setup.Commands(site)).preflight()
        with patch.dict(os.environ, {**env, "TROVE_ENVIRONMENT": "staging"}, clear=True):
            with self.assertRaisesRegex(setup.Stop, "provisioning operator wrapper"):
                setup.Setup(site, setup.Commands(site)).preflight()

    def test_failed_setup_write_does_not_echo_cli_diagnostics(self):
        store = VersionStore()
        with patch.dict(os.environ, {}, clear=True):
            commands = setup.Commands(store)
        result = subprocess.CompletedProcess([], 1, stdout=b"synthetic output", stderr=b"synthetic diagnostic")
        with patch.object(subprocess, "run", return_value=result) as run:
            with self.assertRaises(setup.Stop) as error:
                commands.aws("secretsmanager", "put-secret-value", "--secret-id", store.arn,
                             "--secret-string", "file:///dev/stdin", stdin="synthetic input")
        self.assertEqual(run.call_args.kwargs["input"], b"synthetic input")
        self.assertTrue(run.call_args.kwargs["capture_output"])
        self.assertNotIn("synthetic", str(run.call_args.args))
        self.assertNotIn("synthetic", str(error.exception))

    def test_generated_formats_and_stdin_only_writes(self):
        current = {}
        for name in NAMES:
            store = VersionStore(name=name)
            store.initialize(store.inspect())
            current[name] = json.loads(store.value)
            write, = [call for call in store.calls if call[1] == "put-secret-value"]
            self.assertEqual(write[write.index("--secret-id") + 1], store.arn)
            self.assertEqual(write[write.index("--secret-string") + 1], "file:///dev/stdin")
            self.assertNotIn(store.value, str(store.calls))
            self.assertNotIn("tls-certificate", str(store.calls))
            with self.assertRaisesRegex(ValueError, "approved empty container changed"):
                store.initialize(store.inspect())
            self.assertEqual(sum(call[1] == "put-secret-value" for call in store.calls), 1)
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
                writer.inspect_container(store.call, store.name, **options)
        store.history = {"known": [writer.SETUP_STAGE + "known"]}
        self.assertEqual(writer.inspect_container(store.call, store.name, **options)["current"], None)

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
