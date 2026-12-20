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

Pass --environment explicitly for deployment secrets. It must match the
operator environment and the Environment tag on the source identity keyring.
Only --initialize-certificate permits a new or empty tls-certificate outside
the disposable tlsrehearsal environment. The secret carries the tag
managed-by=external-secrets and the Environment tag. External Secrets stores the
platform certificate there (AWS.md, Stored Certificate). It stays outside the
OpenTofu state, so a rebuild finds the certificate of the previous deployment.

With --inference-provider-key, the script writes only the inference
provider's key, which it reads from standard input, such as from the macOS
Keychain with security find-generic-password -w. It removes one trailing line
break and requires 1 to 4096 printable ASCII characters without spaces. A
rerun replaces the value; the deployment reads it only for the first
credential of its route.
"""

import argparse
import base64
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
        input=stdin, text=True, check=False,
        # A failing CLI may echo even a fragment or a transformation of its input.
        stdout=subprocess.PIPE if stdin is None else subprocess.DEVNULL,
        stderr=subprocess.PIPE if stdin is None else subprocess.DEVNULL,
    )


def has_value(region, name):
    """Read only the version stages of a secret, never its value."""
    result = aws(region, "secretsmanager", "describe-secret", "--secret-id", name,
                 "--query", "VersionIdsToStages")
    if result.returncode != 0:
        raise SystemExit(f"{name}: describe-secret failed. Apply the OpenTofu configuration first.")
    stages = json.loads(result.stdout or "null") or {}
    return any("AWSCURRENT" in labels for labels in stages.values())


def write(region, name, value):
    # The CLI reads the value from standard input; it is never an argument.
    result = aws(region, "secretsmanager", "put-secret-value", "--secret-id", name,
                 "--secret-string", "file:///dev/stdin", "--query", "VersionStages", stdin=value)
    if result.returncode != 0:
        raise SystemExit(f"{name}: put-secret-value failed.")


def deployment_environment(region, expected):
    """Require the operator's intended environment before accessing any certificate or writing."""
    if not re.fullmatch("[a-z][a-z0-9]{1,15}", expected) or os.environ.get("TROVE_ENVIRONMENT") != expected:
        raise SystemExit("TROVE_ENVIRONMENT must match the intended deployment environment.")
    result = aws(region, "secretsmanager", "describe-secret", "--secret-id", KEYRING,
                 "--query", "Tags[?Key=='Environment'].Value")
    if result.returncode != 0:
        raise SystemExit("Cannot verify the deployment environment.")
    tags = json.loads(result.stdout or "null")
    if tags != [expected]:
        raise SystemExit("Missing or conflicting deployment environment.")
    return expected


def certificate_exists(region, environment, initialize):
    """Never infer first use from an absent secret or a missing current version."""
    result = aws(region, "secretsmanager", "describe-secret", "--secret-id", CERTIFICATE,
                 "--query", "{tags: Tags, deleted: DeletedDate, versions: VersionIdsToStages}")
    if result.returncode != 0:
        if "ResourceNotFoundException" in result.stderr:
            if initialize:
                return False
            raise SystemExit(f"{CERTIFICATE}: missing. Check the environment and recover its certificate before rebuilding.")
        raise SystemExit(f"{CERTIFICATE}: describe-secret failed.")
    found = json.loads(result.stdout)
    if found.get("deleted"):
        raise SystemExit(f"{CERTIFICATE}: scheduled for deletion. Stop and review recovery; "
                         "see AWS.md, Deployment Removal.")
    if MANAGED_BY not in (found.get("tags") or []):
        raise SystemExit(f"{CERTIFICATE}: lacks the tag managed-by=external-secrets, without which External Secrets "
                         "cannot save the certificate.")
    environments = [tag.get("Value") for tag in found["tags"] if tag.get("Key") == "Environment"]
    if environments != [environment]:
        raise SystemExit(f"{CERTIFICATE}: missing or conflicting Environment tag. Review the retained store.")
    versions = found.get("versions")
    if initialize and versions in (None, {}):
        return True
    if (not isinstance(versions, dict) or not all(isinstance(labels, list) for labels in versions.values())
            or sum("AWSCURRENT" in labels for labels in versions.values()) != 1):
        raise SystemExit(f"{CERTIFICATE}: missing or ambiguous current version. Check recovery before rebuilding.")
    return True


def create_certificate(region, environment):
    result = aws(region, "secretsmanager", "create-secret", "--name", CERTIFICATE,
                 "--description", "Platform certificate, saved and restored by External Secrets",
                 "--tags", f"Key={MANAGED_BY['Key']},Value={MANAGED_BY['Value']}",
                 f"Key=Environment,Value={environment}", "--query", "Name")
    if result.returncode != 0:
        raise SystemExit(f"{CERTIFICATE}: create-secret failed.")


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
    parser.add_argument("--environment", help="Expected deployment environment. Required except for a provider key alone.")
    parser.add_argument("--replace", action="append", default=[], choices=[name for name in NAMES if name not in KEYRINGS],
                        metavar="NAME", help="Replace the value of this secret. Repeat for several.")
    parser.add_argument("--initialize-certificate", action="store_true",
                        help="First deployment only. Allow creation of an empty certificate secret for initial issuance.")
    parser.add_argument("--inference-provider-key", action="store_true",
                        help=f"Write only {PROVIDER_KEY}, read from standard input.")
    options = parser.parse_args(arguments)

    if options.inference_provider_key:
        if options.replace or options.initialize_certificate:
            parser.error("--inference-provider-key writes only the provider key")
        # This command never touches the certificate. Keep the wrapper default.
        expected = options.environment if options.environment is not None else os.environ.get("TROVE_ENVIRONMENT", "")
        deployment_environment(options.region, expected)
        value = provider_key(sys.stdin)
        has_value(options.region, PROVIDER_KEY)
        write(options.region, PROVIDER_KEY, value)
        print(f"{PROVIDER_KEY}: written")
        return 0

    if options.environment is None:
        parser.error("--environment is required for deployment secrets")
    environment = deployment_environment(options.region, options.environment)
    rehearsal = environment == "tlsrehearsal"
    if rehearsal and options.initialize_certificate:
        parser.error("The TLS rehearsal does not use the production certificate store.")

    # Check every secret before writing any, so a missing one changes nothing.
    present = {name: has_value(options.region, name) for name in NAMES}
    certificate = not rehearsal and certificate_exists(options.region, environment, options.initialize_certificate)
    for name in NAMES:
        if present[name] and name not in options.replace:
            print(f"{name}: kept")
            continue
        write(options.region, name, generate(name))
        print(f"{name}: written")
    if rehearsal:
        return 0
    if certificate:
        print(f"{CERTIFICATE}: kept")
    else:
        create_certificate(options.region, environment)
        print(f"{CERTIFICATE}: created without a value")
    return 0


if __name__ == "__main__":
    sys.exit(main())
