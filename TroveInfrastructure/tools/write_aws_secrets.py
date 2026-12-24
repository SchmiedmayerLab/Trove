#!/usr/bin/env python3
# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

"""Inspect credential history and initialize approved empty containers for AWS setup.

The setup command verifies the provisioning session, certificate store, exact
inventory and consumed approval before calling this module. Only that command
owns the first-write ledger for the two keyrings. External provider credentials
and TLS publication have separate procedures.
"""

import base64
import hashlib
import json
import re
import secrets
import uuid


KEYRING = "source-identity-keyring"
INFERENCE_KEYRING = "inference-keyring"
KEYRINGS = (KEYRING, INFERENCE_KEYRING)
CERTIFICATE = "tls-certificate"
SETUP_STAGE = "TROVESETUP-"
NAMES = (
    "server-db-credentials",
    "server-runtime-db-credentials",
    "server-cleanup-db-credentials",
    "keycloak-db-credentials",
    "keycloak-admin-credentials",
    "server-credentials",
    KEYRING,
    INFERENCE_KEYRING,
)


def password():
    return secrets.token_urlsafe(32)


def generate(name):
    """Return the value in the format AWS.md documents for the secret."""
    if name == "server-db-credentials":
        value = {"username": "trove", "password": password()}
    elif name == "server-runtime-db-credentials":
        value = {"username": "trove_runtime", "password": password()}
    elif name == "server-cleanup-db-credentials":
        value = {"username": "trove_cleanup", "password": password()}
    elif name == "keycloak-db-credentials":
        value = {"username": "keycloak", "password": password()}
    elif name == "keycloak-admin-credentials":
        value = {"username": "admin", "password": password()}
    elif name == "server-credentials":
        value = {"KEYCLOAK_CLIENT_SECRET": password()}
    elif name in KEYRINGS:
        # Same format as the server's create-source-keyring command; the
        # server reads the inference keyring in the same format.
        key_id = str(uuid.uuid4())
        key = base64.b64encode(secrets.token_bytes(32)).decode()
        value = {"currentKeyID": key_id, "keys": [{"id": key_id, "keyBase64": key}], "version": 1}
    else:
        raise ValueError(name)
    return json.dumps(value, sort_keys=True, separators=(",", ":"))


def require(condition, message):
    if not condition:
        raise ValueError(message)


def inspect_container(call, name, *, account, region, environment, allow_pending=False, retained_arn=None):
    """Bind the exact container and complete version history without reading values."""
    require(re.fullmatch(r"[0-9]{12}", account) and re.fullmatch(r"[a-z]{2}-[a-z]+-[0-9]+", region) and
            re.fullmatch(r"[a-z][a-z0-9]{1,15}", environment), "Invalid credential scope.")
    prefix = f"arn:aws:secretsmanager:{region}:{account}:secret:{name}-"
    pattern = re.escape(prefix) + r"[A-Za-z0-9]{6}"
    if retained_arn is not None:
        require(re.fullmatch(pattern, retained_arn), f"{name}: unexpected retained credential ARN.")
    metadata = call("secretsmanager", "describe-secret", "--secret-id", retained_arn or name)
    arn = metadata.get("ARN")
    require(isinstance(arn, str) and re.fullmatch(pattern, arn) and
            metadata.get("Name") == name and not metadata.get("DeletedDate") and not metadata.get("RotationEnabled"),
            f"{name}: unexpected credential container.")
    if retained_arn:
        require(arn == retained_arn, f"{name}: retained credential ARN changed.")
    else:
        tags = metadata.get("Tags") or []
        for tag, expected in (("Project", "Trove"), ("Environment", environment)):
            require([item.get("Value") for item in tags if item.get("Key") == tag] == [expected],
                    f"{name}: unexpected {tag} tag.")
    described = metadata.get("VersionIdsToStages", {})
    result = call("secretsmanager", "list-secret-version-ids", "--secret-id", arn, "--include-deprecated")
    versions = result.get("Versions")
    require(isinstance(versions, list) and not result.get("NextToken") and result.get("ARN", arn) == arn,
            f"{name}: incomplete credential history.")
    history = {}
    labels = set()
    for version in versions:
        identifier = version.get("VersionId")
        stages = version.get("VersionStages") or []
        require(isinstance(identifier, str) and identifier and identifier not in history and
                isinstance(stages, list) and all(isinstance(stage, str) and stage for stage in stages) and
                len(set(stages)) == len(stages) and not labels.intersection(stages) and
                not {"AWSCURRENT", "AWSPREVIOUS"} <= set(stages),
                f"{name}: ambiguous credential history.")
        labels.update(stages)
        history[identifier] = sorted(stages)
    require(isinstance(described, dict) and set(described) <= set(history) and
            all(isinstance(stages, list) and all(isinstance(stage, str) for stage in stages)
                for stages in described.values()) and
            {key: sorted(stages) for key, stages in described.items() if stages} ==
            {key: stages for key, stages in history.items() if stages},
            f"{name}: credential history changed while being read.")
    current = next((version for version, stages in history.items() if "AWSCURRENT" in stages), None)
    if allow_pending:
        require(all(set(stages) <= {"AWSCURRENT", "AWSPREVIOUS", SETUP_STAGE + version}
                    for version, stages in history.items()), f"{name}: unexpected credential staging label.")
        if current is None and history:
            require(len(history) == 1 and all(stages == [SETUP_STAGE + version] for version, stages in history.items()),
                    f"{name}: credential history requires explicit recovery.")
    else:
        require((current is not None or not history) and labels <= {"AWSCURRENT", "AWSPREVIOUS"},
                f"{name}: credential history requires explicit recovery.")
    return {"arn": arn, "current": current, "versions": history}


def initialization_token(arn):
    return hashlib.sha256(f"trove-generated-credential-v1:{arn}".encode()).hexdigest()


def initialize_approved(call, name, approved, *, account, region, environment, before_generate=None, before_write=None):
    """A first write uses a stable token and an isolated stage; it cannot move another current version."""
    require(name in NAMES, "Only generated deployment credentials can be initialized.")

    def inspect(allow_pending=False):
        return inspect_container(call, name, account=account, region=region, environment=environment,
                              allow_pending=allow_pending)

    require(inspect() == approved and approved["current"] is None and not approved["versions"],
            f"{name}: approved empty container changed.")
    arn = approved["arn"]
    token = initialization_token(arn)
    stage = SETUP_STAGE + token
    if name in KEYRINGS:
        require(callable(before_generate) and callable(before_write), "Keyring initialization requires the reviewed custody guard.")
        before_generate(name, approved, token)
    value = generate(name)
    if name in KEYRINGS:
        before_write(name, approved, token)
    call("secretsmanager", "put-secret-value", "--secret-id", arn, "--client-request-token", token,
         "--version-stages", stage, "--secret-string", "file:///dev/stdin", stdin=value)
    found = inspect(allow_pending=True)
    require(found["arn"] == arn and set(found["versions"]) == {token} and found["current"] in (None, token),
            f"{name}: another credential version was established; stop for recovery.")
    if found["current"] is None:
        require(stage in found["versions"][token], f"{name}: staged credential is missing.")
        # Without RemoveFromVersionId this fails if another writer established AWSCURRENT.
        call("secretsmanager", "update-secret-version-stage", "--secret-id", arn,
             "--version-stage", "AWSCURRENT", "--move-to-version-id", token)
        found = inspect(allow_pending=True)
    require(found["current"] == token and set(found["versions"]) == {token}, f"{name}: first write is ambiguous.")
    if stage in found["versions"][token]:
        call("secretsmanager", "update-secret-version-stage", "--secret-id", arn,
             "--version-stage", stage, "--remove-from-version-id", token)
    final = inspect()
    require(final["current"] == token and set(final["versions"]) == {token}, f"{name}: initialization was not confirmed.")
    return final


if __name__ == "__main__":
    raise SystemExit("Use setup_aws_environment.py with the credentials or external-credentials stage.")
