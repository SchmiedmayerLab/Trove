#!/usr/bin/env bash
#
# This source file is part of the Trove open-source project
#
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
#
# SPDX-License-Identifier: MIT
#
# Checks that the operator's access key in the Keychain works: assumes the
# provisioning role, reads the identity, the clusters, the networks and the
# budgets, and confirms that two calls the role must not make are refused.
# Read-only. Prints no secret. The environment is taken from TROVE_ENVIRONMENT
# (default dev).

set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
# The checks run inside aws-operator.sh, which starts this script a second time.
[ "${TROVE_VERIFY:-}" = "run" ] || TROVE_VERIFY=run exec "$HERE/aws-operator.sh" "$0"

FAILED="no"
check() {
  local LABEL="$1" RESULT
  shift
  if RESULT=$("$@" 2>&1); then
    echo "$LABEL $RESULT"
  else
    echo "$LABEL FAILED: $RESULT"
    FAILED="yes"
  fi
}
# Both calls are read-only, so nothing happens if one is allowed by mistake.
refused() {
  local LABEL="$1" RESULT
  shift
  if RESULT=$("$@" 2>&1); then
    echo "$LABEL NOT REFUSED"
    FAILED="yes"
  elif echo "$RESULT" | grep -Eq "UnauthorizedOperation|AccessDenied"; then
    echo "$LABEL refused, as intended"
  else
    echo "$LABEL FAILED for another reason: $RESULT"
    FAILED="yes"
  fi
}

ACCOUNT=$(aws sts get-caller-identity --query Account --output text)
check "Identity:" aws sts get-caller-identity --query Arn --output text
check "EKS clusters:" aws eks list-clusters --query clusters --output text
check "VPCs:" aws ec2 describe-vpcs --query "Vpcs[].VpcId" --output text
check "Budgets (USD):" aws budgets describe-budgets --account-id "$ACCOUNT" \
  --query "Budgets[].BudgetLimit.Amount" --output text
OTHER="us-east-1"
[ "$AWS_REGION" != "us-east-1" ] || OTHER="us-west-2"
refused "Other region ($OTHER):" aws ec2 describe-vpcs --region "$OTHER"
refused "Access keys of the operator:" aws iam list-access-keys --user-name "trove-$TROVE_ENVIRONMENT-operator"
[ "$FAILED" = "no" ]
