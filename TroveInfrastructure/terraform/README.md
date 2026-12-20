<!--
This source file is part of the Trove open-source project
SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
SPDX-License-Identifier: MIT
-->

# OpenTofu Configurations

Each infrastructure configuration provisions one cloud provider with that provider's resources directly.
`aws-cluster` installs Argo CD and the root Application on the cluster that `aws` creates and reads its outputs from the `aws` state.

| Directory | Provider | Guide |
| --- | --- | --- |
| [`aws`](aws) | Amazon EKS | [AWS deployment](../AWS.md) |
| [`aws-cluster`](aws-cluster) | Argo CD on Amazon EKS | [AWS deployment](../AWS.md#argo-cd-and-site-values) |
| [`gke`](gke) | Google Kubernetes Engine | [Google Kubernetes Engine](../README.md#google-kubernetes-engine) |

## Shared Outputs

Every infrastructure configuration exposes these outputs, which the deployment steps read on either provider.
A configuration may add provider-specific outputs.
The AWS configuration omits runtime outputs while its runtime is disabled, preserves its environment outputs, and exposes `runtime_enabled` and `runtime_access_fenced` for rebuilds. Normal AWS cluster installation requires the runtime to be enabled with its access fence open.

| Output | Value |
| --- | --- |
| `cluster_name` | Kubernetes cluster name. |
| `cluster_endpoint` | Kubernetes API endpoint. |
| `load_balancer_addresses` | List of public IPv4 addresses of the ingress load balancer. |
| `secret_reader_identity` | Cloud identity that External Secrets uses to read the deployment secrets. |
| `credentials_command` | Command that writes the cluster credentials to the local kubeconfig. |

`cluster_endpoint` is the bare IP address of the GKE control plane, marked sensitive, and the `https://` URL of the EKS API.

Scripts that read the earlier GKE output names use these names instead:

| Earlier GKE output | Shared output |
| --- | --- |
| `traefik_static_ip`, a string | `load_balancer_addresses`, a list with that one address |
| `external_secrets_sa_email` | `secret_reader_identity` |
| `get_credentials_command` | `credentials_command` |

The [deployment tests](../tools/tests/test_opentofu.py) fail when a configuration lacks one of them.

## AWS Guardrail Tests

From `TroveInfrastructure/terraform/aws`, initialize the locked providers with `tofu init -backend=false -lockfile=readonly`, then run `python3 -B ../../tools/test_aws_guardrails.py`.
The script initializes two temporary copies from the local provider mirror. It runs the mocked guardrail assertions with a cleanup override confined to one copy and verifies that the original lifecycle rules refuse destruction in the other.
No backend state or site values enter either copy.
