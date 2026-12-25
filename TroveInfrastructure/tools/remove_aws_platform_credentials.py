#!/usr/bin/env python3
# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

"""Delete the platform inference credentials of an AWS deployment and check that none remain.

The server and the database operator create one Secrets Manager secret per
platform credential, NAMESPACE-CREDENTIAL, outside the OpenTofu state. Run this
with the provisioning role from terraform/aws during the removal in AWS.md:

    python3 ../../tools/remove_aws_platform_credentials.py --region "$(tofu output -raw region)" \\
      --namespace "$(tofu output -raw inference_platform_namespace)" \\
      --recovery-window-days "$(tofu output -raw secret_recovery_window_days)"

It deletes only secrets whose name is the namespace, a hyphen and a lowercase
UUID, with the recovery window of the deployment's other secrets: 0 deletes
them at once, as in the dev environment, also those already scheduled for
deletion. Afterwards it lists the secrets with
the namespace prefix that remain, those scheduled for deletion included when
the window is 0, and exits with 1 when any remain. It never reads a secret's
value.
"""

import argparse
import functools
import json
import re
import subprocess
import sys


NAMESPACE = re.compile(r"^trove-[a-z0-9-]+-inference-platform$")
UUID = r"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}"


def aws(region, *arguments):
    result = subprocess.run(["aws", "--region", region, "--output", "json", *arguments],
                            capture_output=True, text=True, check=False)
    if result.returncode != 0:
        raise SystemExit(f"aws {arguments[1]} failed.\n{result.stderr}")
    return json.loads(result.stdout or "null")


def is_credential(namespace, name):
    """Whether a secret's name is the namespace, a hyphen and a lowercase UUID."""
    return re.fullmatch(re.escape(namespace) + "-" + UUID, name) is not None


def names(call, namespace, planned_deletion):
    """Names of the secrets whose name starts with NAMESPACE-. CALL runs the AWS CLI and returns its parsed output."""
    found, token = [], None
    while True:
        arguments = ["secretsmanager", "list-secrets", "--filters", f"Key=name,Values={namespace}-",
                     "--max-results", "100", "--query", "{names: SecretList[].Name, next: NextToken}"]
        if planned_deletion:
            arguments.append("--include-planned-deletion")
        if token:
            arguments += ["--next-token", token]
        page = call(*arguments) or {}
        found += [name for name in page.get("names") or [] if name.startswith(namespace + "-")]
        token = page.get("next")
        if not token:
            return sorted(found)


def main(arguments=None):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--region", required=True, help="Region of the deployment, as in the OpenTofu output region.")
    parser.add_argument("--namespace", required=True, help="The OpenTofu output inference_platform_namespace.")
    parser.add_argument("--recovery-window-days", required=True, type=int,
                        help="The OpenTofu output secret_recovery_window_days: 0, or 7 to 30.")
    options = parser.parse_args(arguments)
    if not NAMESPACE.fullmatch(options.namespace):
        parser.error("the namespace is trove-ENVIRONMENT-inference-platform")
    window = options.recovery_window_days
    if window != 0 and not 7 <= window <= 30:
        parser.error("the recovery window is 0 or 7 to 30 days")

    call = functools.partial(aws, options.region)
    deletion = ["--force-delete-without-recovery"] if window == 0 else ["--recovery-window-in-days", str(window)]
    # At once, a secret that is already scheduled for deletion is deleted as well, so a rerun clears it.
    for name in names(call, options.namespace, planned_deletion=window == 0):
        if not is_credential(options.namespace, name):
            print(f"{name}: kept, not a platform credential")
            continue
        call("secretsmanager", "delete-secret", "--secret-id", name, *deletion, "--query", "Name")
        print(f"{name}: deleted" if window == 0 else f"{name}: scheduled for deletion in {window} days")

    remaining = names(call, options.namespace, planned_deletion=window == 0)
    for name in remaining:
        print(f"{name}: remains")
    if remaining:
        return 1
    print("No platform credentials remain.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
