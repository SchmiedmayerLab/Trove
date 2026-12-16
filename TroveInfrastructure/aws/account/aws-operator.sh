#!/usr/bin/env bash
#
# This source file is part of the Trove open-source project
#
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
#
# SPDX-License-Identifier: MIT
#
# Runs one command as the provisioning role: ./aws-operator.sh COMMAND [ARGUMENT ...]
# The environment is taken from TROVE_ENVIRONMENT (default dev).
#
# Reads the operator's access key from the Keychain, assumes the role for one
# hour with the AWS CLI, and passes the temporary credentials to the command in
# its environment. The access key itself reaches only the one `aws sts
# assume-role` process, in its environment. No secret is an argument, printed
# or written to disk.
#
# No credentials or configuration are read from or written to ~/.aws: both
# files are set to /dev/null, every other AWS_ variable of the caller except
# AWS_CA_BUNDLE is removed, and with credentials from the environment the CLI
# keeps no credential cache. The CLI may still read its own bundled or
# user-installed service models and alias file.

set -euo pipefail
[ $# -gt 0 ] || { echo "Usage: aws-operator.sh COMMAND [ARGUMENT ...]" >&2; exit 2; }
export TROVE_ENVIRONMENT="${TROVE_ENVIRONMENT:-dev}"
# Profiles, endpoint overrides, other credentials and role settings of the caller.
for NAME in $(compgen -e | grep '^AWS_' || true); do
  [ "$NAME" = "AWS_CA_BUNDLE" ] || unset "$NAME"
done
export AWS_CONFIG_FILE=/dev/null AWS_SHARED_CREDENTIALS_FILE=/dev/null AWS_PAGER=""
SERVICE="trove-$TROVE_ENVIRONMENT-aws-operator-key"

KEY_ID="" KEY_SECRET="" ROLE_ARN="" REGION="" USER_NAME=""
IFS=$'\n' read -r -d '' KEY_ID KEY_SECRET ROLE_ARN REGION USER_NAME < <(
  security find-generic-password -a trove-aws -s "$SERVICE" -w | base64 -d |
    python3 -I -c 'import json, sys
key = json.load(sys.stdin)
print(key["access_key_id"], key["secret_access_key"], key["role_arn"], key["region"], key["user"], sep="\n")' 2>/dev/null) || true
[ -n "$USER_NAME" ] || { echo "The Keychain holds no $SERVICE; run import-credentials.sh first." >&2; exit 1; }

AWS_SESSION_TOKEN=""
IFS=$'\n' read -r -d '' AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN < <(
  AWS_ACCESS_KEY_ID="$KEY_ID" AWS_SECRET_ACCESS_KEY="$KEY_SECRET" aws sts assume-role --region "$REGION" \
    --role-arn "$ROLE_ARN" --role-session-name "$USER_NAME" --duration-seconds 3600 \
    --query 'Credentials.[AccessKeyId, SecretAccessKey, SessionToken]' --output text | tr '\t' '\n') || true
unset KEY_ID KEY_SECRET
[ -n "$AWS_SESSION_TOKEN" ] || { echo "The provisioning role could not be assumed." >&2; exit 1; }
export AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN AWS_REGION="$REGION" AWS_DEFAULT_REGION="$REGION"
exec "$@"
