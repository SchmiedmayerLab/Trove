#!/usr/bin/env python3
# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

"""Compare external credentials in memory through aws/account/aws-operator.sh.

Only the external-credentials stage of setup_aws_environment.py initializes
credentials after checking version history and verifying setup approval.
Different current values require the documented credential rotation procedure.
"""

import argparse
import ctypes
import hmac
import json
import os
import re
import subprocess
import sys
import uuid

import repeated_reads


DESTINATIONS = {"identity": ("identity-provider-credentials", "clientSecret"),
                "inference": ("inference-provider-key", None),
                "directory": ("directory-credentials", "password")}
SETUP_STAGE = "TROVESETUP-"


class Refused(Exception):
    pass


def require(condition, message):
    if not condition:
        raise Refused(message)


def run(arguments, *, stdin=None):
    try:
        result = repeated_reads.run(arguments, input=stdin, capture_output=True, text=True, timeout=60, check=False)
    except repeated_reads.Unanswered as error:
        raise Refused(str(error)) from None
    except (OSError, subprocess.TimeoutExpired):
        raise Refused(f"{arguments[0]} command unavailable") from None
    require(result.returncode == 0, f"{arguments[0]} command failed")
    return result.stdout


def keychain(service, account):
    # The security CLI sometimes prints a hexadecimal representation of a
    # password. Read the original bytes from macOS Security.framework instead.
    service_bytes, account_bytes = service.encode("utf-8"), account.encode("utf-8")
    require(0 < len(service_bytes) <= 1024 and 0 < len(account_bytes) <= 1024, "Invalid Keychain reference")
    try:
        security = ctypes.CDLL("/System/Library/Frameworks/Security.framework/Security")
    except OSError:
        raise Refused("macOS Keychain unavailable") from None
    find = security.SecKeychainFindGenericPassword
    find.argtypes = [ctypes.c_void_p, ctypes.c_uint32, ctypes.c_char_p, ctypes.c_uint32, ctypes.c_char_p,
                     ctypes.POINTER(ctypes.c_uint32), ctypes.POINTER(ctypes.c_void_p), ctypes.c_void_p]
    find.restype = ctypes.c_int32
    free = security.SecKeychainItemFreeContent
    free.argtypes = [ctypes.c_void_p, ctypes.c_void_p]
    free.restype = ctypes.c_int32
    length, data = ctypes.c_uint32(), ctypes.c_void_p()
    status = find(None, len(service_bytes), service_bytes, len(account_bytes), account_bytes,
                  ctypes.byref(length), ctypes.byref(data), None)
    require(status == 0, "Keychain lookup failed")
    try:
        require(data.value is not None and 0 < length.value <= 4096, "Invalid Keychain credential length")
        return ctypes.string_at(data, length.value).decode("utf-8")
    finally:
        if data.value is not None:
            free(None, data)


def encode(kind, value):
    require(isinstance(value, str) and bool(value) and "\0" not in value and len(value.encode("utf-8")) <= 4096,
            "Invalid external credential")
    field = DESTINATIONS[kind][1]
    if field is None:
        require(all(33 <= ord(character) <= 126 for character in value), "Invalid inference provider key")
        return value
    return json.dumps({field: value}, ensure_ascii=False, separators=(",", ":"))


def matches(kind, value, desired):
    def unique_fields(pairs):
        require(len(dict(pairs)) == len(pairs), "Invalid existing external credential")
        return dict(pairs)

    try:
        field = DESTINATIONS[kind][1]
        if field is not None:
            value = json.loads(value, object_pairs_hook=unique_fields)
            require(isinstance(value, dict) and set(value) == {field} and isinstance(value[field], str),
                    "Invalid existing external credential")
            value = encode(kind, value[field])
        return hmac.compare_digest(value.encode("utf-8"), desired.encode("utf-8"))
    except (ValueError, AttributeError, TypeError):
        raise Refused("Invalid existing external credential") from None


class Store:
    def __init__(self, environment, account, region):
        require(os.environ.get("TROVE_ENVIRONMENT") == environment and os.environ.get("AWS_REGION") == region
                and os.environ.get("AWS_DEFAULT_REGION") == region
                and os.environ.get("AWS_CONFIG_FILE") == os.environ.get("AWS_SHARED_CREDENTIALS_FILE") == "/dev/null"
                and bool(os.environ.get("AWS_SESSION_TOKEN")), "Run through the matching provisioning operator wrapper")
        self.environment = environment
        self.account = account
        self.region = region
        identity = self.aws("sts", "get-caller-identity")
        require(identity.get("Account") == account and str(identity.get("Arn", "")).startswith(
            f"arn:aws:sts::{account}:assumed-role/trove-{environment}-deployer/"), "Unexpected provisioning identity")

    def aws(self, *arguments, stdin=None):
        try:
            return json.loads(run(["aws", "--region", self.region, "--output", "json", "--no-cli-pager",
                                   *arguments], stdin=stdin))
        except ValueError:
            raise Refused("Invalid AWS response") from None

    def describe(self, name, *, retained_arn=None):
        prefix = f"arn:aws:secretsmanager:{self.region}:{self.account}:secret:{name}-"
        if retained_arn:
            require(re.fullmatch(re.escape(prefix) + r"[A-Za-z0-9]{6}", retained_arn) is not None,
                    "Unexpected retained credential ARN")
        metadata = self.aws("secretsmanager", "describe-secret", "--secret-id", retained_arn or name)
        arn = metadata.get("ARN", "")
        require(re.fullmatch(re.escape(prefix) + r"[A-Za-z0-9]{6}", arn) is not None
                and metadata.get("Name") == name and not metadata.get("DeletedDate") and not metadata.get("RotationEnabled"),
                "Unexpected external credential store")
        if retained_arn:
            require(arn == retained_arn, "Unexpected retained credential ARN")
        else:
            for key, expected in (("Environment", self.environment), ("Project", "Trove")):
                tags = [tag.get("Value") for tag in metadata.get("Tags", []) if tag.get("Key") == key]
                require(tags == [expected], "External credential ownership tag mismatch")
        stages = metadata.get("VersionIdsToStages") or {}
        require(isinstance(stages, dict) and all(re.fullmatch(r"[A-Za-z0-9-]{32,64}", version) is not None
                and isinstance(labels, list) and all(isinstance(label, str) for label in labels)
                and len(set(labels)) == len(labels) for version, labels in stages.items()), "Invalid external credential history")
        current = [version for version, labels in stages.items() if "AWSCURRENT" in labels]
        require(len(current) <= 1, "Ambiguous external credential version")
        return arn, stages, current[0] if current else None

    def read(self, arn, version, stage):
        value = self.aws("secretsmanager", "get-secret-value", "--secret-id", arn, "--version-id", version,
                         "--version-stage", stage)
        require(value.get("ARN") == arn and value.get("VersionId") == version and stage in value.get("VersionStages", [])
                and isinstance(value.get("SecretString"), str), "External credential version not confirmed")
        return value["SecretString"]

    def state(self, kind, desired):
        name = DESTINATIONS[kind][0]
        arn, stages, current = self.describe(name)
        candidates = []
        for version, labels in stages.items():
            for label in labels:
                if label.startswith(SETUP_STAGE):
                    require(label == SETUP_STAGE + version and matches(kind, self.read(arn, version, label), desired),
                            f"{name}: conflicting pending initialization")
                    candidates.append(version)
        if current:
            require(matches(kind, self.read(arn, current, "AWSCURRENT"), desired),
                    f"{name}: existing value differs; use the credential rotation procedure")
            return arn, current, tuple(candidates)
        pending = [(version, label) for version, labels in stages.items() for label in labels]
        require(len(pending) <= 1 and (not stages or len(pending) == len(stages)),
                f"{name}: conflicting credential history without a current version")
        if pending:
            version, stage = pending[0]
            require(stage == SETUP_STAGE + version and matches(kind, self.read(arn, version, stage), desired),
                    f"{name}: conflicting pending initialization")
            return arn, None, (version,)
        return arn, None, ()

    def initialize(self, kind, desired, expected_arn):
        arn, current, pending = self.state(kind, desired)
        require(arn == expected_arn, "External credential store changed during setup")
        if current:
            for version in pending:
                self.aws("secretsmanager", "update-secret-version-stage", "--secret-id", arn,
                         "--version-stage", SETUP_STAGE + version, "--remove-from-version-id", version)
            return
        version = pending[0] if pending else str(uuid.uuid4())
        stage = SETUP_STAGE + version
        if not pending:
            self.aws("secretsmanager", "put-secret-value", "--secret-id", arn, "--client-request-token", version,
                     "--version-stages", stage, "--secret-string", "file:///dev/stdin", stdin=desired)
        require(matches(kind, self.read(arn, version, stage), desired), "Staged external credential differs")
        # Secrets Manager automatically attaches AWSCURRENT to the first
        # version. For a genuinely staged version, absence of RemoveFromVersionId
        # refuses promotion if another writer established AWSCURRENT meanwhile.
        confirmed_arn, current, pending = self.state(kind, desired)
        require(confirmed_arn == arn, "External credential store changed during setup")
        if current is None:
            require(pending == (version,), "Unexpected pending initialization")
            self.aws("secretsmanager", "update-secret-version-stage", "--secret-id", arn, "--version-stage", "AWSCURRENT",
                     "--move-to-version-id", version)
            confirmed_arn, current, pending = self.state(kind, desired)
            require(confirmed_arn == arn and current == version, "Current external credential not confirmed")
        for candidate in pending:
            self.aws("secretsmanager", "update-secret-version-stage", "--secret-id", arn,
                     "--version-stage", SETUP_STAGE + candidate, "--remove-from-version-id", candidate)


def synchronize(store, sources, retained_identity, *, apply):
    desired = {}
    for kind, service, account in sources:
        require(kind in DESTINATIONS and kind not in desired, "Invalid or duplicate credential source")
        desired[kind] = encode(kind, keychain(service, account))
    if retained_identity:
        require("identity" not in desired, "Select one identity provider credential source")
        arn, _, current = store.describe("identity-provider-client-secret", retained_arn=retained_identity)
        require(current is not None, "Retained identity provider credential has no current version")
        desired["identity"] = encode("identity", store.read(arn, current, "AWSCURRENT"))
    require(bool(desired), "Select at least one credential source")
    states = {kind: store.state(kind, value) for kind, value in desired.items()}
    for kind, (arn, current, pending) in states.items():
        name = DESTINATIONS[kind][0]
        if apply and (not current or pending):
            store.initialize(kind, desired[kind], arn)
            print(f"{name}: verified")
        else:
            status = "setup cleanup required" if current and pending else "matches" if current else "initialization required"
            print(f"{name}: {status}")
    if apply:
        states = {kind: store.state(kind, value) for kind, value in desired.items()}
    return all(current and not pending for _, current, pending in states.values())


def main(arguments=None):
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument("--environment", required=True)
    parser.add_argument("--account", required=True)
    parser.add_argument("--region", required=True)
    parser.add_argument("--source", metavar=("KIND", "SERVICE", "ACCOUNT"), nargs=3, action="append", default=[],
                        help="Keychain source; kinds are identity, inference, directory")
    parser.add_argument("--retained-identity-arn", help="Exact ARN of a retained identity-provider-client-secret")
    args = parser.parse_args(arguments)
    try:
        require(re.fullmatch(r"[a-z][a-z0-9]{1,15}", args.environment) is not None
                and re.fullmatch(r"[0-9]{12}", args.account) is not None
                and re.fullmatch(r"[a-z]{2}(?:-[a-z]+)+-[0-9]+", args.region) is not None, "Invalid deployment identity")
        store = Store(args.environment, args.account, args.region)
        return 0 if synchronize(store, args.source, args.retained_identity_arn, apply=False) else 1
    except (Refused, KeyError, TypeError, AttributeError, UnicodeError) as error:
        print(str(error) if isinstance(error, Refused) else "Invalid credential setup response", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
