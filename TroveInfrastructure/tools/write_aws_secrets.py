#!/usr/bin/env python3
# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

"""Generate the AWS deployment secret values and write them to Secrets Manager.

Run with the provisioning role after OpenTofu has created the secrets in
terraform/aws. Values are generated here and passed to the AWS CLI on standard
input only; they never appear in OpenTofu state, files, command arguments or
output. A secret that already has a value is kept unless it is named with
--replace. The keyrings are never replaced, because retained data and
credentials need them.

The certificate store is independently registered by the TLS bootstrap, before
generated credential setup. Missing keyrings can only be initialized by the
reviewed environment setup, which guards their first write. First writes use a
stable request token and an isolated stage before confirming the current
version. Existing or ambiguous histories require recovery.

With --inference-provider-key, the script writes only the inference
provider's key, which it reads from standard input, such as from the macOS
Keychain with security find-generic-password -w. It removes one trailing line
break and requires 1 to 4096 printable ASCII characters without spaces. A
rerun replaces the value; the deployment reads it only for the first
credential of its route.
"""

import argparse
import base64
import hashlib
import json
import os
import re
import secrets
import subprocess
import sys
import uuid


KEYRING = "source-identity-keyring"
INFERENCE_KEYRING = "inference-keyring"
KEYRINGS = (KEYRING, INFERENCE_KEYRING)
PROVIDER_KEY = "inference-provider-key"
CERTIFICATE = "tls-certificate"
MANAGED_BY = {"Key": "managed-by", "Value": "external-secrets"}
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


def aws(region, *arguments, stdin=None):
    return subprocess.run(
        ["aws", "--region", region, "--output", "json", *arguments],
        input=stdin, capture_output=True, text=True, check=False,
    )


def require(condition, message):
    if not condition:
        raise ValueError(message)


def inspect_secret(call, name, *, account, region, environment, allow_pending=False, retained_arn=None):
    """Bind the exact container and complete version history without reading values."""
    prefix = f"arn:aws:secretsmanager:{region}:{account}:secret:{name}-"
    metadata = call("secretsmanager", "describe-secret", "--secret-id", retained_arn or name)
    arn = metadata.get("ARN")
    require(isinstance(arn, str) and re.fullmatch(re.escape(prefix) + r"[A-Za-z0-9]{6}", arn) and
            metadata.get("Name") == name and not metadata.get("DeletedDate") and not metadata.get("RotationEnabled"),
            f"{name}: unexpected credential container.")
    if retained_arn:
        require(arn == retained_arn, f"{name}: retained credential ARN changed.")
    else:
        tags = metadata.get("Tags") or []
        for tag, expected in (("Project", "Trove"), ("Environment", environment)):
            require([item.get("Value") for item in tags if item.get("Key") == tag] == [expected],
                    f"{name}: unexpected {tag} tag.")
    described = metadata.get("VersionIdsToStages") or {}
    result = call("secretsmanager", "list-secret-version-ids", "--secret-id", arn, "--include-deprecated")
    versions = result.get("Versions", [])
    require(isinstance(versions, list) and not result.get("NextToken"), f"{name}: incomplete credential history.")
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


def aws_json(region, *arguments, stdin=None):
    result = aws(region, *arguments, stdin=stdin)
    if result.returncode:
        if arguments[:2] == ("secretsmanager", "describe-secret"):
            raise ValueError("describe-secret failed. Apply the OpenTofu configuration first.")
        raise ValueError(f"{arguments[0]} {arguments[1]} failed.")
    return json.loads(result.stdout or "null")


def has_value(region, name):
    """Legacy operator command: never treat historical versions as an empty container."""
    result = aws(region, "secretsmanager", "describe-secret", "--secret-id", name,
                 "--query", "VersionIdsToStages")
    if result.returncode != 0:
        raise SystemExit(f"{name}: describe-secret failed. Apply the OpenTofu configuration first.")
    stages = json.loads(result.stdout or "null") or {}
    current = [version for version, labels in stages.items() if "AWSCURRENT" in labels]
    versions = aws_json(region, "secretsmanager", "list-secret-version-ids", "--secret-id", name, "--include-deprecated")
    require(len(current) <= 1 and (current or not versions.get("Versions")) and not versions.get("NextToken"),
            f"{name}: credential history requires explicit recovery.")
    return bool(current)


def initialization_token(arn):
    return hashlib.sha256(f"trove-generated-credential-v1:{arn}".encode()).hexdigest()


def initialize_approved(call, name, approved, *, account, region, environment, before_generate=None, before_write=None):
    """A first write uses a stable token and an isolated stage; it cannot move another current version."""
    def inspect(allow_pending=False):
        return inspect_secret(call, name, account=account, region=region, environment=environment,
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


def write(region, name, value):
    # The CLI reads the value from standard input; it is never an argument.
    result = aws(region, "secretsmanager", "put-secret-value", "--secret-id", name,
                 "--secret-string", "file:///dev/stdin", "--query", "VersionStages", stdin=value)
    if result.returncode != 0:
        raise SystemExit(f"{name}: put-secret-value failed.")


def certificate_exists(region, account, environment):
    """Check independent store ownership for standalone non-keyring maintenance."""
    result = aws(region, "secretsmanager", "describe-secret", "--secret-id", CERTIFICATE)
    if result.returncode != 0:
        if "ResourceNotFoundException" in result.stderr:
            return False
        raise SystemExit(f"{CERTIFICATE}: describe-secret failed.")
    found = json.loads(result.stdout)
    prefix = f"arn:aws:secretsmanager:{region}:{account}:secret:{CERTIFICATE}-"
    tags = found.get("Tags") or []
    require(found.get("Name") == CERTIFICATE and re.fullmatch(re.escape(prefix) + r"[A-Za-z0-9]{6}",
            found.get("ARN", "")) and not found.get("DeletedDate") and not found.get("RotationEnabled") and
            [tag.get("Value") for tag in tags if tag.get("Key") == "Environment"] == [environment] and
            [tag.get("Value") for tag in tags if tag.get("Key") == "managed-by"] == ["external-secrets"] and
            len([tag for tag in tags if tag.get("Key") == "Hostname" and tag.get("Value")]) == 1,
            f"{CERTIFICATE}: independent certificate store registration differs.")
    return True


def provider_key(stream):
    """Return the key from standard input without one trailing line break, or stop."""
    value = stream.read(4099)
    for ending in ("\r\n", "\n"):
        if value.endswith(ending):
            value = value[:-len(ending)]
            break
    if not 1 <= len(value) <= 4096 or not all(33 <= ord(character) <= 126 for character in value):
        raise SystemExit(f"{PROVIDER_KEY}: expected 1 to 4096 printable ASCII characters without spaces on standard input.")
    return value


def main(arguments=None):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--region", required=True, help="Region of the secrets, as in the OpenTofu output region.")
    parser.add_argument("--replace", action="append", default=[], choices=[name for name in NAMES if name not in KEYRINGS],
                        metavar="NAME", help="Replace the value of this secret. Repeat for several.")
    parser.add_argument("--require-registered-certificate", action="store_true",
                        help="Require the certificate store to exist; never create it as part of credential setup.")
    parser.add_argument("--inference-provider-key", action="store_true",
                        help=f"Write only {PROVIDER_KEY}, read from standard input.")
    options = parser.parse_args(arguments)

    if options.inference_provider_key:
        if options.replace or options.require_registered_certificate:
            parser.error("--inference-provider-key writes only the provider key")
        value = provider_key(sys.stdin)
        has_value(options.region, PROVIDER_KEY)
        write(options.region, PROVIDER_KEY, value)
        print(f"{PROVIDER_KEY}: written")
        return 0

    # Historical manual invocation also uses conditional first writes, under the provisioning identity.
    def call(*args, **kwargs):
        return aws_json(options.region, *args, **kwargs)
    environment = os.environ.get("TROVE_ENVIRONMENT", "dev")
    who = call("sts", "get-caller-identity")
    account = who.get("Account")
    require(isinstance(account, str) and re.fullmatch(r"[0-9]{12}", account) and
            who.get("Arn", "").startswith(f"arn:aws:sts::{account}:assumed-role/trove-{environment}-deployer/"),
            "Unexpected provisioning identity.")
    present = {name: inspect_secret(call, name, account=account, region=options.region, environment=environment)
               for name in NAMES}
    certificate = certificate_exists(options.region, account, environment)
    if not certificate:
        raise SystemExit("The registered certificate store is missing; complete TLS registration first.")
    require(all(present[name]["current"] for name in KEYRINGS),
            "Missing keyrings require the reviewed environment credential setup and identity custody verification.")
    for name in NAMES:
        if present[name]["current"]:
            if name not in options.replace:
                print(f"{name}: kept")
                continue
            write(options.region, name, generate(name))
        else:
            initialize_approved(call, name, present[name], account=account, region=options.region,
                                environment=environment)
        print(f"{name}: written")
    print(f"{CERTIFICATE}: kept")
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (ValueError, KeyError, TypeError, OSError) as error:
        sys.exit(str(error) if type(error) is ValueError and not isinstance(error, json.JSONDecodeError)
                 else "Credential setup evidence is invalid.")
