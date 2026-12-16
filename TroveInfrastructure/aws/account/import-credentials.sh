#!/usr/bin/env bash
#
# This source file is part of the Trove open-source project
#
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
#
# SPDX-License-Identifier: MIT
#
# Decrypts the operator's access key produced by setup-account.sh with the
# transfer key in the login Keychain and stores it in the Keychain as
# trove-ENVIRONMENT-aws-operator-key. The environment is named in the file.
# Prints only the environment, the user name and the account. Neither the
# transfer key nor the access key is written to a file or passed as an
# argument; both move through pipes.
#
# Usage: ./import-credentials.sh trove-ENVIRONMENT-aws-credentials.pem

set -euo pipefail
umask 077

INPUT="${1:?Usage: import-credentials.sh FILE}"
[ -f "$INPUT" ] || { echo "$INPUT is not a file" >&2; exit 1; }
security find-generic-password -a trove-aws -s trove-aws-transfer-key >/dev/null 2>&1 ||
  { echo "The Keychain holds no trove-aws-transfer-key; this Mac cannot decrypt the file." >&2; exit 1; }

# Reads the decrypted key on standard input, checks it and stores it. The
# Keychain commands receive it on their standard input.
STORE='import base64, json, re, subprocess, sys
raw = sys.stdin.buffer.read()
try:
    key = json.loads(raw)
    assert key["type"] == "trove-aws-operator" and key["access_key_id"] and key["secret_access_key"]
    assert re.fullmatch("[a-z][a-z0-9]{1,15}", key["environment"])
    assert key["role_arn"] == "arn:aws:iam::%s:role/trove-%s-deployer" % (key["account"], key["environment"])
    assert key["user"] == "trove-%s-operator" % key["environment"]
except (ValueError, KeyError, TypeError, AssertionError):
    sys.exit("The file does not hold an operator access key for this Mac.")
service = "trove-%s-aws-operator-key" % key["environment"]
item = ["-a", "trove-aws", "-s", service]
encoded = base64.b64encode(raw).decode()
subprocess.run(["security", "delete-generic-password", *item], capture_output=True)
subprocess.run(["security", "-i"], check=True, text=True, input=
               "add-generic-password -a trove-aws -s %s -l \"Trove AWS operator access key\" -w %s\n" % (service, encoded))
read = subprocess.run(["security", "find-generic-password", *item, "-w"], capture_output=True, text=True)
if read.stdout.strip() != encoded:
    subprocess.run(["security", "delete-generic-password", *item], capture_output=True)
    sys.exit("The Keychain did not return the key as it was stored. The item was removed; import the file again.")
print("Environment:", key["environment"])
print("User:", key["user"])
print("Account:", key["account"])
print("Stored in the Keychain as %s." % service)'

openssl smime -decrypt -binary -inform PEM -in "$INPUT" \
  -inkey <(security find-generic-password -a trove-aws -s trove-aws-transfer-key -w | base64 -d) |
  python3 -I -c "$STORE"
