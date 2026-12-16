<!--
This source file is part of the Trove open-source project
SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
SPDX-License-Identifier: MIT
-->

# OpenTofu Configurations

Each directory provisions one cloud provider with that provider's resources directly.

| Directory | Provider | Guide |
| --- | --- | --- |
| [`aws`](aws) | Amazon EKS | [AWS deployment](../AWS.md) |
| [`gke`](gke) | Google Kubernetes Engine | [Google Kubernetes Engine](../README.md#google-kubernetes-engine) |

## Shared Outputs

Every configuration exposes these outputs, which the deployment steps read on either provider.
A configuration may add provider-specific outputs.

| Output | Value |
| --- | --- |
| `cluster_name` | Kubernetes cluster name. |
| `cluster_endpoint` | Kubernetes API endpoint. |
| `load_balancer_addresses` | List of public IPv4 addresses of the ingress load balancer. |
| `secret_reader_identity` | Cloud identity that External Secrets uses to read the deployment secrets. |
| `credentials_command` | Command that writes the cluster credentials to the local kubeconfig. |

The [deployment tests](../tools/tests/test_opentofu.py) fail when a configuration lacks one of them.
