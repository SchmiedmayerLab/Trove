# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

import contextlib
import ctypes
import io
import os
from pathlib import Path
import sys
import unittest
from unittest.mock import Mock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import sync_aws_external_credentials as credentials  # noqa: E402


class FixtureStore(credentials.Store):
    def __init__(self):
        self.environment = "staging"
        self.account = "111122223333"
        self.region = "us-west-2"
        self.versions = {name: {} for name, _ in credentials.DESTINATIONS.values()}
        self.writes = []
        self.interrupt_cleanup = False
        self.competing_value = None
        self.tags = [{"Key": "Environment", "Value": self.environment}, {"Key": "Project", "Value": "Trove"}]

    def arn(self, name):
        return f"arn:aws:secretsmanager:{self.region}:{self.account}:secret:{name}-ABC123"

    def aws(self, *args, stdin=None):
        operation = args[1]
        target = args[args.index("--secret-id") + 1]
        names = [name for name in self.versions if target in (name, self.arn(name))]
        assert len(names) == 1, target
        name = names[0]
        versions = self.versions[name]
        if operation == "describe-secret":
            return {"Name": name, "ARN": self.arn(name), "Tags": self.tags,
                    "VersionIdsToStages": {version: list(entry["stages"]) for version, entry in versions.items()}}
        if operation == "get-secret-value":
            version = args[args.index("--version-id") + 1]
            stage = args[args.index("--version-stage") + 1]
            entry = versions[version]
            assert stage in entry["stages"]
            return {"ARN": self.arn(name), "VersionId": version, "VersionStages": list(entry["stages"]),
                    "SecretString": entry["value"]}
        self.writes.append((name, operation))
        if operation == "put-secret-value":
            version = args[args.index("--client-request-token") + 1]
            stage = args[args.index("--version-stages") + 1]
            assert args[args.index("--secret-string") + 1] == "file:///dev/stdin"
            assert stdin not in args and version not in versions
            labels = [stage] if versions else [stage, "AWSCURRENT"]
            versions[version] = {"value": stdin, "stages": labels}
            return {}
        stage = args[args.index("--version-stage") + 1]
        if "--move-to-version-id" in args:
            version = args[args.index("--move-to-version-id") + 1]
            if self.competing_value is not None:
                winner = "00000000-0000-0000-0000-000000000099"
                versions[winner] = {"value": self.competing_value, "stages": ["AWSCURRENT"]}
                self.competing_value = None
                raise credentials.Refused("Competing writer established AWSCURRENT")
            assert not any(stage in entry["stages"] for entry in versions.values())
            assert "--remove-from-version-id" not in args
            versions[version]["stages"].append(stage)
        else:
            if self.interrupt_cleanup:
                raise credentials.Refused("Fixture interruption")
            version = args[args.index("--remove-from-version-id") + 1]
            versions[version]["stages"].remove(stage)
        return {}


class ExternalCredentialTests(unittest.TestCase):
    def test_standalone_command_only_compares(self):
        args = ["--environment", "dev", "--account", "123456789012", "--region", "us-west-2",
                "--source", "identity", "fixture-service", "fixture-account"]
        with patch.object(credentials, "Store") as store, patch.object(credentials, "synchronize") as sync:
            with contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit) as error:
                credentials.main([*args, "--apply"])
            self.assertEqual(error.exception.code, 2)
            store.assert_not_called()
            sync.assert_not_called()
            self.assertEqual(credentials.main(args), 0)
            sync.assert_called_once_with(store.return_value, [args[-3:]], None, apply=False)

    def sync(self, store, *, apply=False, value="synthetic-key-only", kind="identity"):
        with patch.object(credentials, "keychain", return_value=value), contextlib.redirect_stdout(io.StringIO()) as output:
            result = credentials.synchronize(store, [(kind, "fixture-service", "fixture-account")], None, apply=apply)
        self.assertNotIn(value, output.getvalue())
        return result

    def test_plan_then_initialize_and_retry_without_rewriting(self):
        store = FixtureStore()
        self.assertFalse(self.sync(store))
        self.assertEqual(store.writes, [])
        self.assertTrue(self.sync(store, apply=True))
        self.assertEqual(len(store.writes), 2)
        self.assertTrue(self.sync(store, apply=True))
        self.assertEqual(len(store.writes), 2)
        self.assertTrue(self.sync(store))

    def test_different_current_value_never_overwritten(self):
        store = FixtureStore()
        self.sync(store, apply=True)
        with self.assertRaisesRegex(credentials.Refused, "rotation procedure"):
            self.sync(store, apply=True, value="different-fixture-key")
        self.assertEqual(len(store.writes), 2)

    def test_resume_staged_initialization(self):
        store = FixtureStore()
        name = credentials.DESTINATIONS["identity"][0]
        version = "00000000-0000-0000-0000-000000000001"
        store.versions[name][version] = {"value": credentials.encode("identity", "synthetic-key-only"),
                                        "stages": [credentials.SETUP_STAGE + version]}
        self.assertTrue(self.sync(store, apply=True))
        self.assertEqual([operation for _, operation in store.writes], ["update-secret-version-stage"] * 2)
        self.assertEqual(store.versions[name][version]["stages"], ["AWSCURRENT"])

    def test_retry_cleanup_after_successful_promotion(self):
        store = FixtureStore()
        store.interrupt_cleanup = True
        with self.assertRaises(credentials.Refused):
            self.sync(store, apply=True)
        store.interrupt_cleanup = False
        self.assertFalse(self.sync(store, apply=False))
        self.assertTrue(self.sync(store, apply=True))
        writes = len(store.writes)
        self.assertTrue(self.sync(store, apply=False))
        self.assertEqual(len(store.writes), writes)
        self.assertEqual([operation for _, operation in store.writes].count("put-secret-value"), 1)

    def test_conflicting_pending_version_refused(self):
        store = FixtureStore()
        name = credentials.DESTINATIONS["identity"][0]
        version = "00000000-0000-0000-0000-000000000001"
        store.versions[name][version] = {"value": credentials.encode("identity", "wrong-fixture-key"),
                                        "stages": [credentials.SETUP_STAGE + version]}
        with self.assertRaisesRegex(credentials.Refused, "conflicting pending"):
            self.sync(store, apply=True)
        self.assertEqual(store.writes, [])

    def test_matching_losing_candidate_is_retired_without_changing_current(self):
        store = FixtureStore()
        name = credentials.DESTINATIONS["identity"][0]
        current = "00000000-0000-0000-0000-000000000001"
        losing = "00000000-0000-0000-0000-000000000002"
        value = credentials.encode("identity", "synthetic-key-only")
        store.versions[name][current] = {"value": value, "stages": ["AWSCURRENT"]}
        store.versions[name][losing] = {"value": value, "stages": [credentials.SETUP_STAGE + losing]}
        self.assertTrue(self.sync(store, apply=True))
        self.assertEqual(store.versions[name][current]["stages"], ["AWSCURRENT"])
        self.assertEqual(store.versions[name][losing]["stages"], [])
        self.assertEqual(store.writes, [(name, "update-secret-version-stage")])

    def test_competing_promotion_retains_the_winners_current_version(self):
        store = FixtureStore()
        name = credentials.DESTINATIONS["identity"][0]
        candidate = "00000000-0000-0000-0000-000000000001"
        value = credentials.encode("identity", "synthetic-key-only")
        store.versions[name][candidate] = {"value": value, "stages": [credentials.SETUP_STAGE + candidate]}
        store.competing_value = value
        with self.assertRaisesRegex(credentials.Refused, "Competing writer"):
            self.sync(store, apply=True)
        self.assertTrue(self.sync(store, apply=True))
        winner = "00000000-0000-0000-0000-000000000099"
        self.assertEqual(store.versions[name][winner]["stages"], ["AWSCURRENT"])
        self.assertEqual(store.versions[name][candidate]["stages"], [])

    def test_retained_identity_uses_exact_arn_and_never_reads_keychain(self):
        store = FixtureStore()
        name = "identity-provider-client-secret"
        version = "00000000-0000-0000-0000-000000000001"
        store.versions[name] = {version: {"value": "retained-fixture-secret", "stages": ["AWSCURRENT"]}}
        with patch.object(credentials, "keychain") as keychain, contextlib.redirect_stdout(io.StringIO()) as output:
            self.assertTrue(credentials.synchronize(store, [], store.arn(name), apply=True))
            keychain.assert_not_called()
            self.assertNotIn("retained-fixture-secret", output.getvalue())
        with self.assertRaisesRegex(credentials.Refused, "Unexpected retained credential ARN"):
            store.describe(name, retained_arn=store.arn(name).replace(store.account, "999988887777"))

    def test_credential_ownership_tags_required(self):
        for tags in ([{"Key": "Environment", "Value": "staging"}],
                     [{"Key": "Environment", "Value": "staging"}, {"Key": "Project", "Value": "Other"}]):
            store = FixtureStore()
            store.tags = tags
            with self.assertRaisesRegex(credentials.Refused, "ownership tag"):
                self.sync(store, apply=True)
            self.assertEqual(store.writes, [])

    def test_keychain_reader_preserves_original_bytes_and_releases_buffer(self):
        secret = "fixture\nwith unicode é\r\n"
        data = secret.encode("utf-8")
        buffer = ctypes.create_string_buffer(data)
        framework = Mock()

        def find(_keychain, service_len, service, account_len, account, length, pointer, _item):
            self.assertEqual((service_len, service, account_len, account), (7, b"service", 7, b"account"))
            ctypes.cast(length, ctypes.POINTER(ctypes.c_uint32)).contents.value = len(data)
            ctypes.cast(pointer, ctypes.POINTER(ctypes.c_void_p)).contents.value = ctypes.addressof(buffer)
            return 0

        framework.SecKeychainFindGenericPassword.side_effect = find
        with patch.object(credentials.ctypes, "CDLL", return_value=framework):
            self.assertEqual(credentials.keychain("service", "account"), secret)
        framework.SecKeychainItemFreeContent.assert_called_once()

    def test_value_formats_and_wrapper_refusal(self):
        self.assertEqual(credentials.encode("directory", "fixture spaces"), '{"password":"fixture spaces"}')
        self.assertEqual(credentials.encode("inference", "synthetic-key-only"), "synthetic-key-only")
        with self.assertRaises(credentials.Refused):
            credentials.encode("inference", "bad key")
        with patch.dict(os.environ, {}, clear=True), patch.object(credentials, "run") as run:
            with self.assertRaises(credentials.Refused):
                credentials.Store("staging", "111122223333", "us-west-2")
            run.assert_not_called()


if __name__ == "__main__":
    unittest.main()
