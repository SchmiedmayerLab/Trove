#!/usr/bin/env bash
#
# This source file is part of the Trove open-source project
#
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
#
# SPDX-License-Identifier: MIT
#
# Runs a command (kubectl, helm ...) as the provisioning role against the cluster
# of a kubeconfig: ./kubectl-operator.sh KUBECONFIG kubectl get nodes
# The kubeconfig holds no credential. Its user runs `aws eks get-token`, which
# makes the token from the temporary credentials in the environment. Write it with
#   ./kubectl-operator.sh KUBECONFIG aws eks update-kubeconfig --name CLUSTER_NAME

set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
export KUBECONFIG=${1:?kubeconfig}; shift
exec "$HERE/aws-operator.sh" "$@"
