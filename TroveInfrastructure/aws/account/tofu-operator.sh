#!/usr/bin/env bash
#
# This source file is part of the Trove open-source project
#
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
#
# SPDX-License-Identifier: MIT
#
# Runs OpenTofu in a working copy as the provisioning role of TROVE_ENVIRONMENT (default dev):
#   ./tofu-operator.sh DIRECTORY plan|apply|destroy|output ...
# The session lasts one hour.

set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
DIRECTORY=${1:?directory}; shift
exec "$HERE/aws-operator.sh" tofu -chdir="$DIRECTORY" "$@"
