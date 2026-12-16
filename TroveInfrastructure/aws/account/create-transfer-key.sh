#!/usr/bin/env bash
#
# This source file is part of the Trove open-source project
#
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
#
# SPDX-License-Identifier: MIT
#
# Creates the transfer key for the operator's AWS credentials in the login
# Keychain of this Mac and writes its certificate to FILE. The account's
# administrator passes that file to setup-account.sh with
# --transfer-certificate, which encrypts the operator's access key to the
# certificate, so only this Mac can read it. Run this on the operator Mac before
# the account is set up. One transfer key serves every environment. Write FILE
# outside the repository; the certificate holds no secret. An existing FILE is
# replaced only when it holds an earlier transfer certificate and nothing else,
# and a symbolic link is never written through.
#
# The script can be run again. An existing key is kept and only the certificate
# is written again. The private key is never printed, written to a file or
# passed as an argument. The script prints the fingerprint of its public half, which
# setup-account.sh shows again before it encrypts.
#
# Usage: ./create-transfer-key.sh FILE

set -euo pipefail
umask 077

CERTIFICATE_FILE="${1:?Usage: create-transfer-key.sh FILE}"
# An earlier transfer certificate may be replaced; any other file is kept.
if [ -L "$CERTIFICATE_FILE" ]; then
  echo "$CERTIFICATE_FILE is a symbolic link; choose another file." >&2
  exit 1
fi
if [ -e "$CERTIFICATE_FILE" ]; then
  SUBJECT=$(openssl x509 -noout -subject -nameopt RFC2253 -in "$CERTIFICATE_FILE" 2>/dev/null | tr -d ' ' || true)
  # The file holds the certificate alone, as this script writes it.
  ALONE=$(openssl x509 -in "$CERTIFICATE_FILE" 2>/dev/null || true)
  if [ "$SUBJECT" != "subject=CN=trove-aws-credential-transfer" ] || [ "$ALONE" != "$(<"$CERTIFICATE_FILE")" ]; then
    echo "$CERTIFICATE_FILE exists and is not a transfer certificate; choose another file." >&2
    exit 1
  fi
fi

# Prints the private key that the Keychain holds.
stored() {
  security find-generic-password -a trove-aws -s trove-aws-transfer-key -w | base64 -d
}

if security find-generic-password -a trove-aws -s trove-aws-transfer-key >/dev/null 2>&1; then
  echo "The Keychain already holds trove-aws-transfer-key; it is kept."
else
  KEY=$(openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:3072 2>/dev/null)
  # printf is part of the shell, so the key is not an argument of a process.
  printf 'add-generic-password -a trove-aws -s trove-aws-transfer-key -l "Trove AWS credential transfer key" -w %s\n' \
    "$(printf '%s\n' "$KEY" | base64 | tr -d '\n')" | security -i
  if [ "$(stored)" != "$KEY" ]; then
    security delete-generic-password -a trove-aws -s trove-aws-transfer-key >/dev/null 2>&1 || true
    echo "The Keychain did not return the key as it was stored. The item was removed; nothing else changed." >&2
    exit 1
  fi
  unset KEY
  echo "Stored in the Keychain as trove-aws-transfer-key."
fi
# Decryption uses the private key alone, so a new certificate for the same key
# also opens files that were encrypted to an earlier one.
CERTIFICATE=$(openssl req -new -x509 -key <(stored) -subj "/CN=trove-aws-credential-transfer" -days 60)

printf '%s\n' "$CERTIFICATE" > "$CERTIFICATE_FILE"
chmod 644 "$CERTIFICATE_FILE"
FINGERPRINT=$(printf '%s\n' "$CERTIFICATE" | openssl x509 -noout -pubkey | openssl pkey -pubin -outform DER | openssl dgst -sha256)
echo "Wrote the certificate to $CERTIFICATE_FILE. The fingerprint of the transfer key, which the setup script shows again:"
echo "  SHA-256 ${FINGERPRINT##*= }"
echo "Hand $CERTIFICATE_FILE to the account's administrator, who passes it to setup-account.sh with --transfer-certificate."
